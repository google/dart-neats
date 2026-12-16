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
import 'dart:typed_data';

import 'package:path/path.dart' as p;
import 'package:re2dart/re2dart.dart';
import 'package:source_span/source_span.dart';
import 'package:test/test.dart';

import 'e2e_helpers.dart';

// ---------------------------------------------------------------------------
// Feature #1 Helpers (Pure-Dart YAML parser & portability harness)
// ---------------------------------------------------------------------------

final class _SimpleYaml {
  const _SimpleYaml({
    required this.scalars,
    required this.maps,
    required this.lists,
    required this.sections,
    required this.nonBlockLines,
  });

  final Map<String, String> scalars;
  final Map<String, Map<String, String>> maps;
  final Map<String, List<String>> lists;
  final Set<String> sections;
  final List<String> nonBlockLines;
}

const _yamlProseTopLevelKeys = <String>{
  'description',
  'homepage',
  'repository',
  'issue_tracker',
  'documentation',
};

final _yamlBlockScalarIndicator = RegExp(r'^[>|][+-]?\d*[+-]?$');
final _yamlListItemPattern = RegExp(r'^-(?:\s+(.*))?$');

String _stripYamlComment(String line) {
  var inSingle = false;
  var inDouble = false;
  for (var i = 0; i < line.length; i++) {
    final c = line.codeUnitAt(i);
    if (inDouble) {
      if (c == 0x5C && i + 1 < line.length) {
        i++;
        continue;
      }
      if (c == 0x22) {
        inDouble = false;
      }
      continue;
    }
    if (inSingle) {
      if (c == 0x27) {
        if (i + 1 < line.length && line.codeUnitAt(i + 1) == 0x27) {
          i++;
          continue;
        }
        inSingle = false;
      }
      continue;
    }
    if (c == 0x27) {
      inSingle = true;
    } else if (c == 0x22) {
      inDouble = true;
    } else if (c == 0x23) {
      if (i == 0 ||
          line.codeUnitAt(i - 1) == 0x20 ||
          line.codeUnitAt(i - 1) == 0x09) {
        return line.substring(0, i);
      }
    }
  }
  return line;
}

String _unquoteYaml(String raw) {
  final s = raw.trim();
  if (s.length >= 2 && s.startsWith("'") && s.endsWith("'")) {
    return s.substring(1, s.length - 1).replaceAll("''", "'");
  }
  if (s.length >= 2 && s.startsWith('"') && s.endsWith('"')) {
    final inner = s.substring(1, s.length - 1);
    final out = StringBuffer();
    for (var i = 0; i < inner.length; i++) {
      final c = inner.codeUnitAt(i);
      if (c == 0x5C && i + 1 < inner.length) {
        final next = inner.codeUnitAt(i + 1);
        if (next == 0x22 || next == 0x5C) {
          out.writeCharCode(next);
          i++;
          continue;
        }
      }
      out.writeCharCode(c);
    }
    return out.toString();
  }
  return s;
}

int _findYamlColon(String s) {
  var inSingle = false;
  var inDouble = false;
  for (var i = 0; i < s.length; i++) {
    final c = s.codeUnitAt(i);
    if (inDouble) {
      if (c == 0x5C && i + 1 < s.length) {
        i++;
        continue;
      }
      if (c == 0x22) {
        inDouble = false;
      }
      continue;
    }
    if (inSingle) {
      if (c == 0x27) {
        if (i + 1 < s.length && s.codeUnitAt(i + 1) == 0x27) {
          i++;
          continue;
        }
        inSingle = false;
      }
      continue;
    }
    if (c == 0x27) {
      inSingle = true;
    } else if (c == 0x22) {
      inDouble = true;
    } else if (c == 0x3A) {
      return i;
    }
  }
  return -1;
}

int _yamlFlowBraceDelta(String s) {
  var inSingle = false;
  var inDouble = false;
  var delta = 0;
  for (var i = 0; i < s.length; i++) {
    final c = s.codeUnitAt(i);
    if (inDouble) {
      if (c == 0x5C && i + 1 < s.length) {
        i++;
        continue;
      }
      if (c == 0x22) {
        inDouble = false;
      }
      continue;
    }
    if (inSingle) {
      if (c == 0x27) {
        if (i + 1 < s.length && s.codeUnitAt(i + 1) == 0x27) {
          i++;
          continue;
        }
        inSingle = false;
      }
      continue;
    }
    if (c == 0x27) {
      inSingle = true;
    } else if (c == 0x22) {
      inDouble = true;
    } else if (c == 0x7B) {
      delta++;
    } else if (c == 0x7D) {
      delta--;
    }
  }
  return delta;
}

Map<String, String> _parseYamlFlowMap(String flowText) {
  final result = <String, String>{};
  final trimmed = flowText.trim();
  if (!trimmed.startsWith('{') || !trimmed.endsWith('}')) {
    return result;
  }
  final inner = trimmed.substring(1, trimmed.length - 1);
  final entries = <String>[];
  var inSingle = false;
  var inDouble = false;
  var braceDepth = 0;
  var bracketDepth = 0;
  var start = 0;
  for (var i = 0; i < inner.length; i++) {
    final c = inner.codeUnitAt(i);
    if (inDouble) {
      if (c == 0x5C && i + 1 < inner.length) {
        i++;
        continue;
      }
      if (c == 0x22) {
        inDouble = false;
      }
      continue;
    }
    if (inSingle) {
      if (c == 0x27) {
        if (i + 1 < inner.length && inner.codeUnitAt(i + 1) == 0x27) {
          i++;
          continue;
        }
        inSingle = false;
      }
      continue;
    }
    if (c == 0x27) {
      inSingle = true;
    } else if (c == 0x22) {
      inDouble = true;
    } else if (c == 0x7B) {
      braceDepth++;
    } else if (c == 0x7D) {
      if (braceDepth > 0) {
        braceDepth--;
      }
    } else if (c == 0x5B) {
      bracketDepth++;
    } else if (c == 0x5D) {
      if (bracketDepth > 0) {
        bracketDepth--;
      }
    } else if (c == 0x2C && braceDepth == 0 && bracketDepth == 0) {
      entries.add(inner.substring(start, i));
      start = i + 1;
    }
  }
  entries.add(inner.substring(start));

  for (final entry in entries) {
    final part = entry.trim();
    if (part.isEmpty) {
      continue;
    }
    final colonIdx = _findYamlColon(part);
    if (colonIdx == -1) {
      continue;
    }
    final k = _unquoteYaml(part.substring(0, colonIdx));
    final v = _unquoteYaml(part.substring(colonIdx + 1));
    result[k] = v;
  }
  return result;
}

_SimpleYaml _parseSimpleYaml(String content) {
  final scalars = <String, String>{};
  final maps = <String, Map<String, String>>{};
  final lists = <String, List<String>>{};
  final sections = <String>{};
  final nonBlockLines = <String>[];

  String? currentSection;
  int? sectionChildIndent;
  String? blockScalarKey;
  final blockLines = <String>[];
  String? flowMapKey;
  var flowMapDepth = 0;
  final flowMapBuffer = StringBuffer();

  void flushBlockScalar() {
    if (blockScalarKey != null) {
      scalars[blockScalarKey!] = blockLines.join(' ').trim();
      blockScalarKey = null;
      blockLines.clear();
    }
  }

  void flushFlowMap() {
    if (flowMapKey != null) {
      maps[flowMapKey!] = _parseYamlFlowMap(flowMapBuffer.toString());
      flowMapKey = null;
      flowMapDepth = 0;
      flowMapBuffer.clear();
    }
  }

  for (final rawLine in content.split(RegExp(r'\r?\n'))) {
    if (blockScalarKey != null) {
      if (rawLine.trim().isEmpty) {
        continue;
      }
      if (rawLine.startsWith(' ') || rawLine.startsWith('\t')) {
        blockLines.add(rawLine.trim());
        continue;
      }
      flushBlockScalar();
    }

    final noComment = _stripYamlComment(rawLine);
    if (noComment.trim().isEmpty) {
      continue;
    }

    if (flowMapKey != null) {
      nonBlockLines.add(noComment);
      flowMapBuffer
        ..write(' ')
        ..write(noComment.trim());
      flowMapDepth += _yamlFlowBraceDelta(noComment);
      if (flowMapDepth <= 0) {
        flushFlowMap();
      }
      continue;
    }

    final indent = noComment.length - noComment.trimLeft().length;
    final trimmed = noComment.trim();

    if (indent == 0) {
      final colonIdx = _findYamlColon(trimmed);
      if (colonIdx == -1) {
        continue;
      }
      final key = _unquoteYaml(trimmed.substring(0, colonIdx));
      final rest = trimmed.substring(colonIdx + 1).trim();
      if (rest.isEmpty) {
        currentSection = key;
        sectionChildIndent = null;
        sections.add(key);
        nonBlockLines.add(noComment);
      } else if (_yamlBlockScalarIndicator.hasMatch(rest)) {
        blockScalarKey = key;
        blockLines.clear();
        currentSection = null;
        sectionChildIndent = null;
      } else if (rest.startsWith('{')) {
        sections.add(key);
        currentSection = null;
        sectionChildIndent = null;
        nonBlockLines.add(noComment);
        final delta = _yamlFlowBraceDelta(rest);
        if (delta <= 0 && rest.endsWith('}')) {
          maps[key] = _parseYamlFlowMap(rest);
        } else {
          flowMapKey = key;
          flowMapDepth = delta;
          flowMapBuffer
            ..clear()
            ..write(rest);
        }
      } else {
        scalars[key] = _unquoteYaml(rest);
        currentSection = null;
        sectionChildIndent = null;
        if (!_yamlProseTopLevelKeys.contains(key)) {
          nonBlockLines.add(noComment);
        }
      }
    } else if (currentSection != null) {
      nonBlockLines.add(noComment);
      sectionChildIndent ??= indent;
      if (indent != sectionChildIndent) {
        continue;
      }
      final listMatch = _yamlListItemPattern.firstMatch(trimmed);
      if (listMatch != null) {
        (lists[currentSection] ??= <String>[]).add(
          _unquoteYaml(listMatch.group(1) ?? ''),
        );
      } else {
        final colonIdx = _findYamlColon(trimmed);
        if (colonIdx != -1) {
          final k = _unquoteYaml(trimmed.substring(0, colonIdx));
          final v = _unquoteYaml(trimmed.substring(colonIdx + 1));
          (maps[currentSection] ??= <String, String>{})[k] = v;
        }
      }
    }
  }

  flushBlockScalar();
  flushFlowMap();
  return _SimpleYaml(
    scalars: scalars,
    maps: maps,
    lists: lists,
    sections: sections,
    nonBlockLines: nonBlockLines,
  );
}

String _stripDartComments(String source) {
  final out = StringBuffer();
  var i = 0;
  while (i < source.length) {
    final c = source.codeUnitAt(i);
    if (c == 0x27 || c == 0x22) {
      final quote = c;
      out.writeCharCode(c);
      i++;
      while (i < source.length) {
        final sc = source.codeUnitAt(i);
        out.writeCharCode(sc);
        if (sc == 0x5C && i + 1 < source.length) {
          i++;
          out.writeCharCode(source.codeUnitAt(i));
        } else if (sc == quote) {
          i++;
          break;
        }
        i++;
      }
      continue;
    }
    if (c == 0x2F &&
        i + 1 < source.length &&
        source.codeUnitAt(i + 1) == 0x2F) {
      i += 2;
      while (i < source.length && source.codeUnitAt(i) != 0x0A) {
        i++;
      }
      continue;
    }
    if (c == 0x2F &&
        i + 1 < source.length &&
        source.codeUnitAt(i + 1) == 0x2A) {
      var depth = 1;
      i += 2;
      while (i < source.length && depth > 0) {
        if (source.codeUnitAt(i) == 0x2F &&
            i + 1 < source.length &&
            source.codeUnitAt(i + 1) == 0x2A) {
          depth++;
          i += 2;
        } else if (source.codeUnitAt(i) == 0x2A &&
            i + 1 < source.length &&
            source.codeUnitAt(i + 1) == 0x2F) {
          depth--;
          i += 2;
        } else {
          i++;
        }
      }
      out.write(' ');
      continue;
    }
    out.writeCharCode(c);
    i++;
  }
  return out.toString();
}

List<String> _parseMakefileDepfileRhs(String depText) {
  final unfolded = depText.replaceAll(RegExp(r'\\\r?\n'), ' ');
  final tokens = <String>[];
  for (final rawLine in unfolded.split(RegExp(r'\r?\n'))) {
    final line = rawLine.trim();
    if (line.isEmpty || line.startsWith('#')) {
      continue;
    }
    var colonIdx = -1;
    for (var i = 0; i < line.length; i++) {
      if (line.codeUnitAt(i) == 0x5C && i + 1 < line.length) {
        i++;
        continue;
      }
      if (line.codeUnitAt(i) == 0x3A) {
        if (i == 1 &&
            i + 1 < line.length &&
            (line.codeUnitAt(i + 1) == 0x5C ||
                line.codeUnitAt(i + 1) == 0x2F)) {
          continue;
        }
        colonIdx = i;
        break;
      }
    }
    if (colonIdx == -1) {
      continue;
    }
    final rhs = line.substring(colonIdx + 1);
    final current = StringBuffer();
    for (var i = 0; i < rhs.length; i++) {
      final c = rhs.codeUnitAt(i);
      if (c == 0x5C && i + 1 < rhs.length) {
        final next = rhs.codeUnitAt(i + 1);
        if (next == 0x20 || next == 0x09 || next == 0x5C || next == 0x3A) {
          current.writeCharCode(next);
          i++;
          continue;
        }
      }
      if (c == 0x20 || c == 0x09) {
        if (current.isNotEmpty) {
          tokens.add(current.toString());
          current.clear();
        }
      } else {
        current.writeCharCode(c);
      }
    }
    if (current.isNotEmpty) {
      tokens.add(current.toString());
    }
  }
  return tokens;
}

bool _isPathUnderDir(String candidatePath, String dirPath) {
  final normCand = p.normalize(candidatePath);
  final normDir = p.normalize(dirPath);
  return normCand == normDir || p.isWithin(normDir, normCand);
}

String _stripKnownHostRoot(
  String depPath, {
  required List<String> hostRoots,
}) {
  final norm = p.normalize(depPath);
  final pubCacheMatch = RegExp(
    r'[/\\]\.pub-cache[/\\]|[/\\]hosted[/\\][^/\\]+[/\\][^/\\]+[/\\]lib[/\\]|[/\\]git[/\\][^/\\]+[/\\]lib[/\\]',
  ).firstMatch(norm);
  if (pubCacheMatch != null) {
    return norm.substring(pubCacheMatch.start);
  }
  for (final root in hostRoots) {
    if (_isPathUnderDir(norm, root)) {
      final rel = p.relative(norm, from: p.normalize(root));
      return '${p.separator}$rel';
    }
  }
  return norm;
}

const _portabilityHarnessSource = r'''
import 'package:re2dart/re2dart.dart';

@ScannerConfig(
  mode: ScannerMode.table,
  unicode: true,
  codeStrategy: CodeStrategy.loopSwitch,
  tableLayout: TableCompression.auto,
)
final class _PortablePullScanner extends Scanner<String> {
  _PortablePullScanner(super.source, {super.sourceUrl});

  @ScanRule(r'[a-z]+')
  String word() => match.text;

  @ScanRule.string('if')
  String kwIf() => 'IF';

  @override
  String? scan() {
    if (position >= source.length) {
      return null;
    }
    final start = position;
    position = source.length;
    setMatchRange(start, position);
    return source.substring(start, position);
  }
}

final class _PortableSinkScanner extends Scanner<void> {
  _PortableSinkScanner(super.source);

  int count = 0;

  @override
  void scan() {
    if (position < source.length) {
      setMatchRange(position, source.length);
      position = source.length;
      count++;
    }
  }
}

void main() {
  final cfg = const ScannerConfig();
  final r1 = const ScanRule(r'a+');
  final r2 = const ScanRule.string('b');
  final modes = ScannerMode.values;
  final strategies = CodeStrategy.values;
  final layouts = TableLayout.values;
  final policies = MatchPolicy.values;

  final pull = _PortablePullScanner('hello', sourceUrl: Uri.parse('a.txt'));
  final token = pull.scan();
  final sink = _PortableSinkScanner('world')..scan();
  final lazy = createLazySourceFile('abc\ndef', url: Uri.parse('b.txt'));
  final span = lazy.span(0, 3);

  final ascii = decodeScannerTable(encodeScannerTable(List<int>.filled(128, 1)));
  final bmpHigh = decodeScannerTable(
    encodeScannerTable(List<int>.filled(1024, 0)),
  );
  final bmpLow = decodeScannerTable(encodeScannerTable(List<int>.filled(64, 1)));
  final table = ScannerTable.equivalenceStride(
    asciiEc: ascii,
    bmpHigh: bmpHigh,
    bmpLow: bmpLow,
    classCount: 2,
    strideShift: 1,
    startOfInput: 2,
    afterLineTerminator: 2,
    afterWord: 2,
    afterLeadSurrogate: 2,
    afterNonWord: 2,
    unicode: true,
    unicodeIgnoreCaseWordBoundary: false,
    needsMarker: false,
    isLongestMatch: true,
    registerCount: 0,
    maxSpecial: 0,
    stateAcceptRule: decodeScannerTable(encodeScannerTable(const <int>[0, 1])),
    stateEofAcceptRule: decodeScannerTable(
      encodeScannerTable(const <int>[0, 1]),
    ),
    trans: decodeScannerTable(encodeScannerTable(const <int>[0, 0, 0, 2])),
  );
  validateScannerTable(table);
  final regs = createTableRegisters(table);
  final out = createTableMatchOut();
  final rA = runTableMatch(table, 'x', 0, regs, out);
  final rB = runTableMatchAt(table, 'x', 0, regs, out);

  print(
    '${cfg.mode}:${r1.pattern}:${r2.isLiteral}:'
    '${modes.length}:${strategies.length}:${layouts.length}:${policies.length}:'
    '$token:${sink.count}:${span.text}:$rA:$rB:${out[0]}..${out[1]}',
  );
}
''';

// ---------------------------------------------------------------------------
// Feature #2 Helpers & Annotated Fixture Class (Zero Primary Constructors)
// ---------------------------------------------------------------------------

@ScannerConfig(
  mode: ScannerMode.table,
  unicode: false,
  codeStrategy: CodeStrategy.nestedIfs,
  tableLayout: TableCompression.rowDisplacement,
  maxRepeat: 64,
  maxTnfaStates: 2048,
  maxTdfaStates: 1024,
)
final class _AnnotatedFixture {
  _AnnotatedFixture(this.label);

  final String label;

  @ScanRule(r'[a-z]+', caseSensitive: false, multiLine: true, dotAll: true)
  String identifier() => label;

  @ScanRule.string('SELECT', caseSensitive: false)
  String selectKeyword() => label;
}

ScannerConfig _makeRuntimeConfig({
  ScannerMode mode = ScannerMode.code,
  bool unicode = true,
  CodeStrategy codeStrategy = CodeStrategy.loopSwitch,
  TableLayout tableLayout = TableLayout.auto,
  int maxRepeat = 1000,
  int? maxTnfaStates,
  int? maxTdfaStates,
}) => ScannerConfig(
  mode: mode,
  unicode: unicode,
  codeStrategy: codeStrategy,
  tableLayout: tableLayout,
  maxRepeat: maxRepeat,
  maxTnfaStates: maxTnfaStates,
  maxTdfaStates: maxTdfaStates,
);

ScanRule _makeRuntimeRule(
  String pattern, {
  bool caseSensitive = true,
  bool multiLine = false,
  bool dotAll = false,
}) => ScanRule(
  pattern,
  caseSensitive: caseSensitive,
  multiLine: multiLine,
  dotAll: dotAll,
);

ScanRule _makeRuntimeStringRule(
  String pattern, {
  bool caseSensitive = true,
}) => ScanRule.string(pattern, caseSensitive: caseSensitive);

// ---------------------------------------------------------------------------
// Feature #3 Test Scanner Subclasses & Custom Exception
// ---------------------------------------------------------------------------

final class _CustomUnmatchedException implements Exception {
  const _CustomUnmatchedException(this.span);

  final FileSpan span;

  @override
  String toString() => 'CustomUnmatched(${span.text})';
}

final class _EmptyOrWordPullScanner extends Scanner<String> {
  _EmptyOrWordPullScanner(super.source);

  @override
  String? scan() {
    if (position >= source.length) {
      return null;
    }
    final start = position;
    position = source.length;
    setMatchRange(start, position);
    return source.substring(start, position);
  }
}

final class _EmptyOrWordSinkScanner extends Scanner<void> {
  _EmptyOrWordSinkScanner(super.source);

  final List<String> seen = <String>[];

  @override
  void scan() {
    if (position >= source.length) {
      return;
    }
    final start = position;
    position = source.length;
    setMatchRange(start, position);
    seen.add(match.text);
  }
}

final class _CustomOnUnmatchedScanner extends Scanner<String> {
  _CustomOnUnmatchedScanner(super.source, {super.sourceUrl});

  final List<FileSpan> recorded = <FileSpan>[];

  @override
  Never onUnmatched(FileSpan span) {
    recorded.add(span);
    throw _CustomUnmatchedException(span);
  }

  @override
  String? scan() {
    if (position >= source.length) {
      return null;
    }
    final c = source.codeUnitAt(position);
    if (c >= 0x61 && c <= 0x7A) {
      final start = position;
      position++;
      setMatchRange(start, position);
      return source.substring(start, position);
    }
    onUnmatched(file.span(position, position + 1));
  }
}

final class _CatchAllRecoveryScanner extends Scanner<String> {
  _CatchAllRecoveryScanner(super.source, {super.sourceUrl});

  final List<FileSpan> badSpans = <FileSpan>[];

  @override
  String? scan() {
    while (position < source.length) {
      final c = source.codeUnitAt(position);
      final start = position;
      position++;
      setMatchRange(start, position);
      if (c >= 0x61 && c <= 0x7A) {
        return source.substring(start, position);
      }
      // Catch-all recovery rule records invalid span and continues scanning.
      badSpans.add(match);
    }
    return null;
  }
}

final class _BoundsTestScanner extends Scanner<String> {
  _BoundsTestScanner(super.source, {super.sourceUrl});

  int parseSlice(String text, int start, int end) =>
      parseIntCapture(text, start, end);

  void applyMatchRange(int start, int end) => setMatchRange(start, end);

  Never triggerUnmatched(int start, int end) =>
      onUnmatched(file.span(start, end));

  @override
  String? scan() => null;
}

// ---------------------------------------------------------------------------
// Feature #4 Lazy SourceFile Parity Helper
// ---------------------------------------------------------------------------

void _expectLineColumnParity(SourceFile lazy, SourceFile eager, String source) {
  expect(lazy.length, source.length);
  expect(lazy.length, eager.length);
  expect(lazy.lines, eager.lines);
  for (var l = 0; l < eager.lines; l++) {
    expect(lazy.getOffset(l), eager.getOffset(l), reason: 'getOffset($l)');
  }
  for (var o = 0; o <= source.length; o++) {
    final expectedLine = eager.getLine(o);
    final expectedCol = eager.getColumn(o);
    expect(lazy.getLine(o), expectedLine, reason: 'getLine($o)');
    expect(lazy.getColumn(o), expectedCol, reason: 'getColumn($o)');
    expect(
      lazy.getColumn(o, line: expectedLine),
      expectedCol,
      reason: 'getColumn($o, line: $expectedLine)',
    );
    expect(
      lazy.getOffset(expectedLine, expectedCol),
      o,
      reason: 'getOffset($expectedLine, $expectedCol)',
    );
    final lazyLoc = lazy.location(o);
    final eagerLoc = eager.location(o);
    expect(lazyLoc.offset, o);
    expect(lazyLoc.line, expectedLine);
    expect(lazyLoc.column, expectedCol);
    expect(lazyLoc.toolString, eagerLoc.toolString);
  }
}

// ---------------------------------------------------------------------------
// Feature #5 Shared 16-Bit Table Builder Helpers (Dart ^3.11.0 Compliant)
// ---------------------------------------------------------------------------

const _sentinel = 0xFFFF;
const _opSetPos = 0;
const _opSetNeg = 1;
const _opCopy = 2;

final class _ClassifierData {
  const _ClassifierData({
    required this.asciiEc,
    required this.bmpHigh,
    required this.bmpLow,
    required this.classCount,
  });

  final Uint16List asciiEc;
  final Uint16List bmpHigh;
  final Uint16List bmpLow;
  final int classCount;
}

_ClassifierData _buildClassifier({
  required int classCount,
  Map<int, int> singles = const <int, int>{},
  int defaultClass = 1,
}) {
  final unitToEc = List<int>.filled(65536, defaultClass);
  for (final entry in singles.entries) {
    unitToEc[entry.key] = entry.value;
  }

  final asciiEc = Uint16List.fromList(unitToEc.sublist(0, 128));
  final blockIndexByPage = <String, int>{};
  final bmpHighUnits = List<int>.filled(1024, 0);
  final bmpLowUnits = <int>[];

  for (var page = 0; page < 1024; page++) {
    final slice = unitToEc.sublist(page * 64, (page + 1) * 64);
    final key = String.fromCharCodes(slice);
    final existing = blockIndexByPage[key];
    if (existing != null) {
      bmpHighUnits[page] = existing;
    } else {
      final id = blockIndexByPage.length;
      blockIndexByPage[key] = id;
      bmpLowUnits.addAll(slice);
      bmpHighUnits[page] = id;
    }
  }

  return _ClassifierData(
    asciiEc: asciiEc,
    bmpHigh: Uint16List.fromList(bmpHighUnits),
    bmpLow: Uint16List.fromList(bmpLowUnits),
    classCount: classCount,
  );
}

({Uint16List offsets, Uint16List ops}) _buildTagBytecode(
  List<List<(int op, int dst, int src)>> cmds,
) {
  assert(cmds.isNotEmpty && cmds[0].isEmpty);
  final offsets = <int>[];
  final ops = <int>[];
  for (final cmd in cmds) {
    offsets.add(ops.length ~/ 3);
    for (final (op, dst, src) in cmd) {
      ops
        ..add(op)
        ..add(dst)
        ..add(src);
    }
  }
  offsets.add(ops.length ~/ 3);
  return (
    offsets: Uint16List.fromList(offsets),
    ops: Uint16List.fromList(ops),
  );
}

final class _Arc {
  const _Arc({
    this.to = 0,
    this.tag = 0,
    this.laRule = 0,
    this.laTag = 0,
  });

  final int to;
  final int tag;
  final int laRule;
  final int laTag;
}

final class _DfaSpec {
  const _DfaSpec({
    required this.stateCount,
    required this.classifier,
    required this.startOfInput,
    required this.afterLineTerminator,
    required this.afterWord,
    required this.afterLeadSurrogate,
    required this.afterNonWord,
    required this.stateAcceptRule,
    required this.stateEofAcceptRule,
    required this.arcs,
    this.maxSpecialIndex = 0,
    this.stateAcceptTag,
    this.stateEofAcceptTag,
    this.tagCmds,
    this.ruleMatchEndReg,
    this.registerCount = 0,
    this.unicode = true,
    this.needsMarker = false,
    this.isLongestMatch = true,
  });

  final int stateCount;
  final int maxSpecialIndex;
  final _ClassifierData classifier;
  final int startOfInput;
  final int afterLineTerminator;
  final int afterWord;
  final int afterLeadSurrogate;
  final int afterNonWord;
  final List<int> stateAcceptRule;
  final List<int>? stateAcceptTag;
  final List<int> stateEofAcceptRule;
  final List<int>? stateEofAcceptTag;
  final Map<(int state, int ec), _Arc> arcs;
  final List<List<(int op, int dst, int src)>>? tagCmds;
  final Uint16List? ruleMatchEndReg;
  final int registerCount;
  final bool unicode;
  final bool needsMarker;
  final bool isLongestMatch;

  ScannerTable toEquivalenceStride() {
    final k = classifier.classCount;
    var strideShift = (k - 1).bitLength;
    if (strideShift < 1) {
      strideShift = 1;
    }
    final stride = 1 << strideShift;
    final totalSlots = (stateCount + 1) * stride;

    final trans = List<int>.filled(totalSlots, 0);
    final hasTransTag = arcs.values.any((a) => a.tag != 0);
    final hasLa = arcs.values.any((a) => a.laRule != 0);
    final hasLaTag = arcs.values.any((a) => a.laTag != 0);

    final transTag = hasTransTag ? List<int>.filled(totalSlots, 0) : null;
    final transLaRule = hasLa ? List<int>.filled(totalSlots, 0) : null;
    final transLaTag = hasLaTag ? List<int>.filled(totalSlots, 0) : null;

    for (final entry in arcs.entries) {
      final (s, ec) = entry.key;
      final arc = entry.value;
      final slot = (s << strideShift) | ec;
      trans[slot] = arc.to << strideShift;
      if (transTag != null) {
        transTag[slot] = arc.tag;
      }
      if (transLaRule != null) {
        transLaRule[slot] = arc.laRule;
      }
      if (transLaTag != null) {
        transLaTag[slot] = arc.laTag;
      }
    }

    final bytecode = tagCmds != null ? _buildTagBytecode(tagCmds!) : null;

    return ScannerTable.equivalenceStride(
      asciiEc: classifier.asciiEc,
      bmpHigh: classifier.bmpHigh,
      bmpLow: classifier.bmpLow,
      classCount: k,
      strideShift: strideShift,
      startOfInput: startOfInput << strideShift,
      afterLineTerminator: afterLineTerminator << strideShift,
      afterWord: afterWord << strideShift,
      afterLeadSurrogate: afterLeadSurrogate << strideShift,
      afterNonWord: afterNonWord << strideShift,
      unicode: unicode,
      unicodeIgnoreCaseWordBoundary: false,
      needsMarker: needsMarker,
      isLongestMatch: isLongestMatch,
      registerCount: registerCount,
      maxSpecial: maxSpecialIndex << strideShift,
      stateAcceptRule: Uint16List.fromList(stateAcceptRule),
      stateAcceptTag: stateAcceptTag == null
          ? null
          : Uint16List.fromList(stateAcceptTag!),
      stateEofAcceptRule: Uint16List.fromList(stateEofAcceptRule),
      stateEofAcceptTag: stateEofAcceptTag == null
          ? null
          : Uint16List.fromList(stateEofAcceptTag!),
      trans: Uint16List.fromList(trans),
      transTag: transTag == null ? null : Uint16List.fromList(transTag),
      transLookaheadRule: transLaRule == null
          ? null
          : Uint16List.fromList(transLaRule),
      transLookaheadTag: transLaTag == null
          ? null
          : Uint16List.fromList(transLaTag),
      tagCmdOffsets: bytecode?.offsets,
      tagCmdOps: bytecode?.ops,
      ruleMatchEndReg: ruleMatchEndReg,
    );
  }

  ScannerTable toRowDisplacement() {
    final k = classifier.classCount;
    final defaultState = List<int>.filled(stateCount + 1, 0);
    final defaultTag = List<int>.filled(stateCount + 1, 0);
    final rowEntries = <int, List<(int ec, _Arc arc)>>{};

    for (var s = 1; s <= stateCount; s++) {
      final counts = <(int, int), int>{};
      for (var ec = 1; ec < k; ec++) {
        final arc = arcs[(s, ec)] ?? const _Arc();
        if (arc.laRule == 0) {
          final pair = (arc.to, arc.tag);
          counts[pair] = (counts[pair] ?? 0) + 1;
        }
      }
      var bestPair = (0, 0);
      var bestCount = -1;
      for (final entry in counts.entries) {
        if (entry.value > bestCount ||
            (entry.value == bestCount && entry.key == (0, 0))) {
          bestCount = entry.value;
          bestPair = entry.key;
        }
      }
      defaultState[s] = bestPair.$1;
      defaultTag[s] = bestPair.$2;

      final nonDefault = <(int, _Arc)>[];
      for (var ec = 1; ec < k; ec++) {
        final arc = arcs[(s, ec)] ?? const _Arc();
        if (arc.laRule != 0 ||
            arc.to != bestPair.$1 ||
            arc.tag != bestPair.$2) {
          nonDefault.add((ec, arc));
        }
      }
      rowEntries[s] = nonDefault;
    }

    final orderedStates = List<int>.generate(stateCount, (i) => i + 1)
      ..sort(
        (a, b) => rowEntries[b]!.length.compareTo(rowEntries[a]!.length),
      );

    final base = List<int>.filled(stateCount + 1, 0);
    final check = <int>[];
    final nextState = <int>[];
    final nextTag = <int>[];
    final nextLaRule = <int>[];
    final nextLaTag = <int>[];

    void ensureCapacity(int length) {
      while (check.length < length) {
        check.add(_sentinel);
        nextState.add(0);
        nextTag.add(0);
        nextLaRule.add(0);
        nextLaTag.add(0);
      }
    }

    for (final s in orderedStates) {
      final entries = rowEntries[s]!;
      var b = 0;
      while (true) {
        var fits = true;
        for (final (ec, _) in entries) {
          final idx = b + ec;
          if (idx < check.length && check[idx] != _sentinel) {
            fits = false;
            break;
          }
        }
        if (fits) {
          break;
        }
        b++;
      }
      base[s] = b;
      ensureCapacity(b + k);
      for (final (ec, arc) in entries) {
        final idx = b + ec;
        check[idx] = s;
        nextState[idx] = arc.to;
        nextTag[idx] = arc.tag;
        nextLaRule[idx] = arc.laRule;
        nextLaTag[idx] = arc.laTag;
      }
    }

    var maxBase = 0;
    for (final b in base) {
      if (b > maxBase) {
        maxBase = b;
      }
    }
    ensureCapacity(maxBase + k);

    final hasDefaultTag = defaultTag.any((t) => t != 0);
    final hasNextTag = nextTag.any((t) => t != 0);
    final hasLa = nextLaRule.any((r) => r != 0);
    final hasLaTag = nextLaTag.any((t) => t != 0);
    final bytecode = tagCmds != null ? _buildTagBytecode(tagCmds!) : null;

    return ScannerTable.rowDisplacement(
      asciiEc: classifier.asciiEc,
      bmpHigh: classifier.bmpHigh,
      bmpLow: classifier.bmpLow,
      classCount: k,
      startOfInput: startOfInput,
      afterLineTerminator: afterLineTerminator,
      afterWord: afterWord,
      afterLeadSurrogate: afterLeadSurrogate,
      afterNonWord: afterNonWord,
      unicode: unicode,
      unicodeIgnoreCaseWordBoundary: false,
      needsMarker: needsMarker,
      isLongestMatch: isLongestMatch,
      registerCount: registerCount,
      maxSpecial: maxSpecialIndex,
      stateAcceptRule: Uint16List.fromList(stateAcceptRule),
      stateAcceptTag: stateAcceptTag == null
          ? null
          : Uint16List.fromList(stateAcceptTag!),
      stateEofAcceptRule: Uint16List.fromList(stateEofAcceptRule),
      stateEofAcceptTag: stateEofAcceptTag == null
          ? null
          : Uint16List.fromList(stateEofAcceptTag!),
      base: Uint16List.fromList(base),
      check: Uint16List.fromList(check),
      nextState: Uint16List.fromList(nextState),
      defaultState: Uint16List.fromList(defaultState),
      defaultTag: hasDefaultTag ? Uint16List.fromList(defaultTag) : null,
      nextTag: hasNextTag ? Uint16List.fromList(nextTag) : null,
      nextLookaheadRule: hasLa ? Uint16List.fromList(nextLaRule) : null,
      nextLookaheadTag: hasLaTag ? Uint16List.fromList(nextLaTag) : null,
      tagCmdOffsets: bytecode?.offsets,
      tagCmdOps: bytecode?.ops,
      ruleMatchEndReg: ruleMatchEndReg,
    );
  }
}

Uint16List _replaceUnit(Uint16List s, int index, int unit) {
  final units = Uint16List.fromList(s);
  units[index] = unit;
  return units;
}

ScannerTable _copyStrideTable(
  ScannerTable t, {
  Uint16List? asciiEc,
  Uint16List? bmpHigh,
  Uint16List? bmpLow,
  int? classCount,
  int? strideShift,
  int? startOfInput,
  Uint16List? stateAcceptRule,
  Uint16List? stateEofAcceptRule,
  Uint16List? trans,
  Uint16List? tagCmdOffsets,
  Uint16List? tagCmdOps,
  Uint16List? ruleMatchEndReg,
}) => ScannerTable.equivalenceStride(
  asciiEc: asciiEc ?? t.asciiEc,
  bmpHigh: bmpHigh ?? t.bmpHigh,
  bmpLow: bmpLow ?? t.bmpLow,
  classCount: classCount ?? t.classCount,
  strideShift: strideShift ?? t.strideShift,
  startOfInput: startOfInput ?? t.startOfInput,
  afterLineTerminator: t.afterLineTerminator,
  afterWord: t.afterWord,
  afterLeadSurrogate: t.afterLeadSurrogate,
  afterNonWord: t.afterNonWord,
  unicode: t.unicode,
  unicodeIgnoreCaseWordBoundary: t.unicodeIgnoreCaseWordBoundary,
  needsMarker: t.needsMarker,
  isLongestMatch: t.isLongestMatch,
  registerCount: t.registerCount,
  maxSpecial: t.maxSpecial,
  stateAcceptRule: stateAcceptRule ?? t.stateAcceptRule,
  stateAcceptTag: t.stateAcceptTag,
  stateEofAcceptRule: stateEofAcceptRule ?? t.stateEofAcceptRule,
  stateEofAcceptTag: t.stateEofAcceptTag,
  trans: trans ?? t.trans,
  transTag: t.transTag,
  transLookaheadRule: t.transLookaheadRule,
  transLookaheadTag: t.transLookaheadTag,
  tagCmdOffsets: tagCmdOffsets ?? t.tagCmdOffsets,
  tagCmdOps: tagCmdOps ?? t.tagCmdOps,
  ruleMatchEndReg: ruleMatchEndReg ?? t.ruleMatchEndReg,
);

ScannerTable _copyRowTable(
  ScannerTable t, {
  int? startOfInput,
  Uint16List? base,
  Uint16List? check,
  Uint16List? nextState,
  Uint16List? defaultState,
}) => ScannerTable.rowDisplacement(
  asciiEc: t.asciiEc,
  bmpHigh: t.bmpHigh,
  bmpLow: t.bmpLow,
  classCount: t.classCount,
  startOfInput: startOfInput ?? t.startOfInput,
  afterLineTerminator: t.afterLineTerminator,
  afterWord: t.afterWord,
  afterLeadSurrogate: t.afterLeadSurrogate,
  afterNonWord: t.afterNonWord,
  unicode: t.unicode,
  unicodeIgnoreCaseWordBoundary: t.unicodeIgnoreCaseWordBoundary,
  needsMarker: t.needsMarker,
  isLongestMatch: t.isLongestMatch,
  registerCount: t.registerCount,
  maxSpecial: t.maxSpecial,
  stateAcceptRule: t.stateAcceptRule,
  stateAcceptTag: t.stateAcceptTag,
  stateEofAcceptRule: t.stateEofAcceptRule,
  stateEofAcceptTag: t.stateEofAcceptTag,
  base: base ?? t.base,
  check: check ?? t.check,
  nextState: nextState ?? t.nextState,
  defaultState: defaultState ?? t.defaultState,
  defaultTag: t.defaultTag,
  nextTag: t.nextTag,
  nextLookaheadRule: t.nextLookaheadRule,
  nextLookaheadTag: t.nextLookaheadTag,
  tagCmdOffsets: t.tagCmdOffsets,
  tagCmdOps: t.tagCmdOps,
  ruleMatchEndReg: t.ruleMatchEndReg,
);

void main() {
  // =========================================================================
  // Feature #1: Workspace & Package Setup (Tier 2) — 7 tests
  // =========================================================================
  group('Feature #1: Workspace & Package Setup (Tier 2)', () {
    test(
      're2dart/pubspec.yaml has exact non-empty semver 0.1.0-wip and sdk ^3.11.0 (not ^3.13.0+)',
      () {
        final pubspecFile = File(
          p.join(E2eWorkspacePaths.re2dartPackageDir, 'pubspec.yaml'),
        );
        final parsed = _parseSimpleYaml(pubspecFile.readAsStringSync());

        final version = parsed.scalars['version'];
        expect(version, isNotNull);
        expect(version!.trim(), isNotEmpty);
        expect(
          RegExp(r'^\d+\.\d+\.\d+(?:-[0-9A-Za-z.-]+)?$').hasMatch(version),
          isTrue,
        );
        expect(version, '0.1.0-wip');

        final sdk = parsed.maps['environment']?['sdk'];
        expect(sdk, '^3.11.0');
        expect(sdk, isNot(startsWith('^3.13')));
        expect(sdk, isNot(startsWith('^3.14')));
      },
    );

    test(
      're2dart/pubspec.yaml excludes forbidden native/FFI/benchmark packages across all sections',
      () {
        final pubspecFile = File(
          p.join(E2eWorkspacePaths.re2dartPackageDir, 'pubspec.yaml'),
        );
        final rawText = pubspecFile.readAsStringSync();
        final parsed = _parseSimpleYaml(rawText);

        expect(parsed.sections.contains('dependency_overrides'), isFalse);
        expect(parsed.maps.containsKey('dependency_overrides'), isFalse);
        expect(parsed.scalars.containsKey('dependency_overrides'), isFalse);

        const forbidden = <String>[
          'ffi',
          'ffigen',
          'native_assets',
          'native_assets_cli',
          'hooks',
          'code_assets',
          'jni',
          'jnigen',
          'objective_c',
          'bench_press',
          're2c',
        ];
        final depSections = <String>[
          'dependencies',
          'dev_dependencies',
          'dependency_overrides',
        ];
        for (final section in depSections) {
          final entries = parsed.maps[section] ?? const <String, String>{};
          for (final pkg in forbidden) {
            expect(
              entries.containsKey(pkg),
              isFalse,
              reason: '$section must not depend on $pkg',
            );
          }
        }
        final nonBlockText = parsed.nonBlockLines.join('\n');
        for (final pkg in forbidden) {
          final keyPattern = RegExp(
            '(?:^\\s*|[{,]\\s*)[\'"]?${RegExp.escape(pkg)}[\'"]?\\s*:',
            multiLine: true,
          );
          expect(
            keyPattern.hasMatch(nonBlockText),
            isFalse,
            reason:
                'Non-block pubspec.yaml lines must not contain dependency key $pkg',
          );
        }
      },
    );

    test(
      're2dart/analysis_options.yaml exists and enables package lints without blanket exclusions',
      () {
        final file = File(
          p.join(E2eWorkspacePaths.re2dartPackageDir, 'analysis_options.yaml'),
        );
        expect(file.existsSync(), isTrue);

        final text = file.readAsStringSync();
        expect(text.trim(), isNotEmpty);
        expect(
          RegExp(
            r'^\s*include:\s*package:(?:dart_flutter_team_lints|lints)/',
            multiLine: true,
          ).hasMatch(text),
          isTrue,
        );
        expect(
          RegExp(
            r'''^\s*-\s*['"]?\*\*(?:/\*)?['"]?\s*$''',
            multiLine: true,
          ).hasMatch(text),
          isFalse,
        );
      },
    );

    test(
      're2dart/lib/re2dart.dart contains zero Dart 3.13+ primary constructors and zero forbidden imports',
      () {
        final barrelFile = File(
          p.join(E2eWorkspacePaths.re2dartPackageDir, 'lib', 're2dart.dart'),
        );
        final raw = barrelFile.readAsStringSync();
        final stripped = _stripDartComments(raw);

        expect(
          RegExp(r'\bimport\s+').hasMatch(stripped),
          isFalse,
          reason: 'Public barrel must not contain import directives',
        );
        for (final forbidden in const <String>[
          'dart:io',
          'dart:ffi',
          'dart:mirrors',
          'package:analyzer',
          'package:build',
          'package:source_gen',
          'package:cli_util',
        ]) {
          expect(
            stripped.contains(forbidden),
            isFalse,
            reason: 'Public barrel must not mention $forbidden',
          );
        }
        expect(
          RegExp(r'\bclass\s+[A-Za-z_]\w*(?:<[^>]*>)?\s*\(').hasMatch(stripped),
          isFalse,
          reason: 'Public barrel must not contain primary constructor syntax',
        );

        final statements = stripped
            .split(';')
            .map((s) => s.trim())
            .where((s) => s.isNotEmpty)
            .toList();
        expect(statements, isNotEmpty);
        final libraryPattern = RegExp(
          r'^library(?:\s+[A-Za-z_]\w*(?:\.[A-Za-z_]\w*)*)?$',
        );
        final exportPattern = RegExp(
          r'''^export\s+(?:'[^']+'|"[^"]+")(?:\s+(?:show|hide)\s+[A-Za-z_]\w*(?:\s*,\s*[A-Za-z_]\w*)*)*$''',
        );
        var exportCount = 0;
        for (var i = 0; i < statements.length; i++) {
          final stmt = statements[i];
          if (i == 0 && libraryPattern.hasMatch(stmt)) {
            continue;
          }
          expect(
            exportPattern.hasMatch(stmt),
            isTrue,
            reason: 'Bad stmt: $stmt',
          );
          exportCount++;
        }
        expect(exportCount, greaterThan(0));
      },
    );

    test(
      'package:re2dart/re2dart.dart JS dump-info graph emits zero dart:io bytes and zero compiler/codegen packages',
      () async {
        final tempDir = Directory.systemTemp.createTempSync(
          're2dart_e2e_js_info_',
        );
        addTearDown(() {
          if (tempDir.existsSync()) {
            tempDir.deleteSync(recursive: true);
          }
        });

        final entryPath = p.join(tempDir.path, 'portable_entry.dart');
        final outJsPath = p.join(tempDir.path, 'out.js');
        final infoPath = '$outJsPath.info.json';
        File(entryPath).writeAsStringSync(_portabilityHarnessSource);

        final result = await Process.run(Platform.resolvedExecutable, <String>[
          'compile',
          'js',
          '-O0',
          '--dump-info=json',
          '--packages=${E2eWorkspacePaths.e2ePackageConfigPath}',
          '-o',
          outJsPath,
          entryPath,
        ]);

        expect(
          result.exitCode,
          0,
          reason: 'dart compile js failed:\n${result.stdout}\n${result.stderr}',
        );
        expect(File(outJsPath).lengthSync(), greaterThan(0));
        expect(File(infoPath).existsSync(), isTrue);

        final decoded =
            jsonDecode(File(infoPath).readAsStringSync())
                as Map<String, Object?>;
        final elements = decoded['elements']! as Map<String, Object?>;
        final librariesRaw = elements['library'];

        final libEntries = <Map<String, Object?>>[];
        if (librariesRaw is List<Object?>) {
          for (final item in librariesRaw) {
            libEntries.add(item! as Map<String, Object?>);
          }
        } else if (librariesRaw is Map<String, Object?>) {
          for (final item in librariesRaw.values) {
            libEntries.add(item! as Map<String, Object?>);
          }
        } else {
          fail(
            'Unexpected elements.library shape: ${librariesRaw.runtimeType}',
          );
        }

        final sizeByUri = <String, int>{};
        for (final lib in libEntries) {
          final uri =
              (lib['canonicalUri'] as String?) ??
              (lib['name'] as String?) ??
              '';
          final size = (lib['size'] as num?)?.toInt() ?? 0;
          sizeByUri[uri] = (sizeByUri[uri] ?? 0) + size;
        }

        // Non-vacuity: package:re2dart MUST be present in the compiled graph
        // and emit non-zero runtime bytes (proving it was not tree-shaken away).
        final re2dartEntries = sizeByUri.entries
            .where((e) => e.key.startsWith('package:re2dart/'))
            .toList();
        expect(
          re2dartEntries,
          isNotEmpty,
          reason: 'Expected package:re2dart in dump-info libraries',
        );
        final re2dartEmittedBytes = re2dartEntries.fold<int>(
          0,
          (sum, e) => sum + e.value,
        );
        expect(
          re2dartEmittedBytes,
          greaterThan(0),
          reason:
              'Expected non-zero emitted JS bytes for package:re2dart/, '
              'got $re2dartEmittedBytes across $re2dartEntries',
        );

        // Native/VM-only SDK libraries must emit zero bytes.
        for (final vmLib in const <String>[
          'dart:io',
          'dart:isolate',
          'dart:ffi',
          'dart:mirrors',
        ]) {
          expect(
            sizeByUri[vmLib] ?? 0,
            0,
            reason:
                'Expected $vmLib emitted size == 0, got ${sizeByUri[vmLib]}',
          );
        }

        // Compiler/codegen/CLI/native/benchmark packages must not appear at all.
        const forbiddenPrefixes = <String>[
          'package:analyzer/',
          'package:build/',
          'package:source_gen/',
          'package:cli_util/',
          'package:args/',
          'package:ffi/',
          'package:ffigen/',
          'package:native_assets_cli/',
          'package:bench_press/',
          'package:re2c/',
        ];
        for (final uri in sizeByUri.keys) {
          for (final prefix in forbiddenPrefixes) {
            expect(
              uri.startsWith(prefix),
              isFalse,
              reason: 'Forbidden library in JS runtime graph: $uri',
            );
          }
        }
      },
    );

    test(
      'package:re2dart/re2dart.dart compiles to WebAssembly with zero forbidden packages in depfile',
      () async {
        final tempDir = Directory.systemTemp.createTempSync(
          're2dart_e2e_wasm_',
        );
        addTearDown(() {
          if (tempDir.existsSync()) {
            tempDir.deleteSync(recursive: true);
          }
        });

        final entryPath = p.join(tempDir.path, 'portable_entry.dart');
        final outWasmPath = p.join(tempDir.path, 'out.wasm');
        final depPath = p.join(tempDir.path, 'out.d');
        File(entryPath).writeAsStringSync(_portabilityHarnessSource);

        final result = await Process.run(Platform.resolvedExecutable, <String>[
          'compile',
          'wasm',
          '-O0',
          '--depfile=$depPath',
          '--packages=${E2eWorkspacePaths.e2ePackageConfigPath}',
          '-o',
          outWasmPath,
          entryPath,
        ]);

        expect(
          result.exitCode,
          0,
          reason:
              'dart compile wasm failed:\n${result.stdout}\n${result.stderr}',
        );
        expect(File(outWasmPath).existsSync(), isTrue);
        expect(File(outWasmPath).lengthSync(), greaterThan(0));
        expect(File(depPath).existsSync(), isTrue);

        final depText = File(depPath).readAsStringSync();
        final rhsDeps = _parseMakefileDepfileRhs(depText);

        final normTempDir = p.normalize(tempDir.path);
        final resolvedTempDir = p.normalize(tempDir.resolveSymbolicLinksSync());
        final normEntry = p.normalize(entryPath);
        final resolvedEntry = p.normalize(
          File(entryPath).resolveSymbolicLinksSync(),
        );

        bool isTempOrEntry(String dep) {
          final norm = p.normalize(dep);
          if (norm == normEntry ||
              norm == resolvedEntry ||
              _isPathUnderDir(norm, normTempDir) ||
              _isPathUnderDir(norm, resolvedTempDir)) {
            return true;
          }
          final f = File(dep);
          if (f.existsSync()) {
            final resolved = p.normalize(f.resolveSymbolicLinksSync());
            if (resolved == normEntry ||
                resolved == resolvedEntry ||
                _isPathUnderDir(resolved, normTempDir) ||
                _isPathUnderDir(resolved, resolvedTempDir)) {
              return true;
            }
          }
          return false;
        }

        final externalDeps = rhsDeps.where((d) => !isTempOrEntry(d)).toList();

        final rawBarrelPath = p.normalize(
          p.join(E2eWorkspacePaths.re2dartPackageDir, 'lib', 're2dart.dart'),
        );
        final resolvedBarrelPath = p.normalize(
          File(rawBarrelPath).resolveSymbolicLinksSync(),
        );
        final barrelSuffixPattern = RegExp(
          r'[/\\]re2dart[/\\]lib[/\\]re2dart\.dart$',
        );
        final hasRe2dartBarrel = externalDeps.any((dep) {
          final norm = p.normalize(dep);
          if (norm == rawBarrelPath ||
              norm == resolvedBarrelPath ||
              barrelSuffixPattern.hasMatch(norm)) {
            return true;
          }
          final f = File(dep);
          if (f.existsSync() &&
              p.normalize(f.resolveSymbolicLinksSync()) == resolvedBarrelPath) {
            return true;
          }
          return false;
        });
        expect(
          hasRe2dartBarrel,
          isTrue,
          reason:
              'Expected resolved re2dart barrel ($resolvedBarrelPath) in wasm '
              'depfile RHS dependencies (excluding tempDir):\n$externalDeps',
        );

        final rawRe2dartLibDir = p.normalize(
          p.join(E2eWorkspacePaths.re2dartPackageDir, 'lib'),
        );
        final resolvedRe2dartLibDir = p.normalize(
          Directory(rawRe2dartLibDir).resolveSymbolicLinksSync(),
        );
        bool isInsideRe2dartLib(String dep) {
          final norm = p.normalize(dep);
          if (_isPathUnderDir(norm, rawRe2dartLibDir) ||
              _isPathUnderDir(norm, resolvedRe2dartLibDir)) {
            return true;
          }
          final f = File(dep);
          if (f.existsSync() &&
              _isPathUnderDir(
                p.normalize(f.resolveSymbolicLinksSync()),
                resolvedRe2dartLibDir,
              )) {
            return true;
          }
          return false;
        }

        final hostRoots = <String>[
          p.normalize(E2eWorkspacePaths.workspaceRoot),
          p.normalize(
            Directory(
              E2eWorkspacePaths.workspaceRoot,
            ).resolveSymbolicLinksSync(),
          ),
          p.normalize(
            Directory(Platform.resolvedExecutable).parent.parent.path,
          ),
        ];
        final sdkRootDir = Directory(Platform.resolvedExecutable).parent.parent;
        if (sdkRootDir.existsSync()) {
          hostRoots.add(p.normalize(sdkRootDir.resolveSymbolicLinksSync()));
        }
        final pubCacheEnv = Platform.environment['PUB_CACHE'];
        if (pubCacheEnv != null && pubCacheEnv.isNotEmpty) {
          hostRoots.add(p.normalize(pubCacheEnv));
          final pubCacheDir = Directory(pubCacheEnv);
          if (pubCacheDir.existsSync()) {
            hostRoots.add(p.normalize(pubCacheDir.resolveSymbolicLinksSync()));
          }
        }

        final forbiddenPkgPattern = RegExp(
          r'[/\\](?:analyzer|build|source_gen|cli_util|args|ffi|ffigen|native_assets_cli|bench_press|re2c)(?:-[^/\\\s]+)?[/\\]lib[/\\]',
        );
        for (final dep in externalDeps) {
          if (isInsideRe2dartLib(dep)) {
            continue;
          }
          final candidate = _stripKnownHostRoot(dep, hostRoots: hostRoots);
          expect(
            forbiddenPkgPattern.hasMatch(candidate),
            isFalse,
            reason:
                'Forbidden package found in wasm depfile token "$dep" '
                '(normalized: "$candidate"):\n$depText',
          );
        }
      },
    );

    test(
      'root pubspec.yaml workspace entry for re2dart/ is unique, uses trailing slash, and resolves on disk',
      () {
        final rootPubspecFile = File(
          p.join(E2eWorkspacePaths.workspaceRoot, 'pubspec.yaml'),
        );
        final parsed = _parseSimpleYaml(rootPubspecFile.readAsStringSync());
        final entries = parsed.lists['workspace'];
        expect(entries, isNotNull);

        for (final entry in entries!) {
          expect(
            entry.endsWith('/'),
            isTrue,
            reason: 'Workspace entry "$entry" must end with /',
          );
        }

        final matching = entries
            .where((e) => e == 're2dart' || e == 're2dart/')
            .toList();
        expect(matching, const <String>['re2dart/']);
        expect(
          Directory(E2eWorkspacePaths.re2dartPackageDir).existsSync(),
          isTrue,
        );
      },
    );
  });

  // =========================================================================
  // Feature #2: Core Annotations & Enums (Tier 2) — 7 tests
  // =========================================================================
  group('Feature #2: Core Annotations & Enums (Tier 2)', () {
    test(
      'const metadata annotations compile on class/methods and canonicalize identically',
      () {
        final fixture = _AnnotatedFixture('ok');
        expect(fixture.identifier(), 'ok');
        expect(fixture.selectKeyword(), 'ok');

        const defaultA = ScannerConfig();
        const defaultB = ScannerConfig();
        expect(identical(defaultA, defaultB), isTrue);

        const layoutCfg = ScannerConfig(
          tableLayout: TableLayout.rowDisplacement,
        );
        const compressionCfg = ScannerConfig(
          tableLayout: TableCompression.rowDisplacement,
        );
        expect(identical(layoutCfg, compressionCfg), isTrue);

        const ruleA = ScanRule('a');
        const ruleB = ScanRule('a');
        expect(identical(ruleA, ruleB), isTrue);

        const strA = ScanRule.string('a');
        const strB = ScanRule.string('a');
        expect(identical(strA, strB), isTrue);
        expect(identical(ruleA, strA), isFalse);
      },
    );

    test('ScannerConfig preserves every non-default combination of fields', () {
      const cfg1 = ScannerConfig(
        mode: ScannerMode.table,
        unicode: false,
        codeStrategy: CodeStrategy.nestedIfs,
        tableLayout: TableLayout.equivalenceStride,
        maxRepeat: 1,
        maxTnfaStates: 100,
        maxTdfaStates: 50,
      );
      expect(cfg1.mode, ScannerMode.table);
      expect(cfg1.unicode, isFalse);
      expect(cfg1.codeStrategy, CodeStrategy.nestedIfs);
      expect(cfg1.tableLayout, TableLayout.equivalenceStride);
      expect(cfg1.maxRepeat, 1);
      expect(cfg1.maxTnfaStates, 100);
      expect(cfg1.maxTdfaStates, 50);

      const cfg2 = ScannerConfig(
        mode: ScannerMode.regexp,
        unicode: false,
        codeStrategy: CodeStrategy.classSwitch,
        tableLayout: TableLayout.rowDisplacement,
        maxRepeat: 0,
        maxTnfaStates: 1,
        maxTdfaStates: 1,
      );
      expect(cfg2.mode, ScannerMode.regexp);
      expect(cfg2.unicode, isFalse);
      expect(cfg2.codeStrategy, CodeStrategy.classSwitch);
      expect(cfg2.tableLayout, TableLayout.rowDisplacement);
      expect(cfg2.maxRepeat, 0);
      expect(cfg2.maxTnfaStates, 1);
      expect(cfg2.maxTdfaStates, 1);

      const cfg3 = ScannerConfig(
        mode: ScannerMode.code,
        unicode: true,
        codeStrategy: CodeStrategy.stateFunctions,
        tableLayout: TableCompression.auto,
        maxRepeat: 100000,
        maxTnfaStates: null,
        maxTdfaStates: 50000,
      );
      expect(cfg3.mode, ScannerMode.code);
      expect(cfg3.unicode, isTrue);
      expect(cfg3.codeStrategy, CodeStrategy.stateFunctions);
      expect(cfg3.tableLayout, TableLayout.auto);
      expect(cfg3.maxRepeat, 100000);
      expect(cfg3.maxTnfaStates, isNull);
      expect(cfg3.maxTdfaStates, 50000);
    });

    test(
      'ScanRule.string forces isLiteral=true, multiLine=false, dotAll=false even with caseSensitive: false',
      () {
        const s1 = ScanRule.string('abc');
        const s2 = ScanRule.string('abc', caseSensitive: false);
        const s3 = ScanRule.string('a\nb', caseSensitive: false);

        for (final rule in const <ScanRule>[s1, s2, s3]) {
          expect(rule.isLiteral, isTrue);
          expect(rule.multiLine, isFalse);
          expect(rule.dotAll, isFalse);
        }
        expect(s1.caseSensitive, isTrue);
        expect(s2.caseSensitive, isFalse);
        expect(s3.caseSensitive, isFalse);
        expect(s3.pattern, 'a\nb');
        expect(const ScanRule('abc') == s1, isFalse);
      },
    );

    test(
      'ScanRule and ScanRule.string preserve empty pattern, regex metacharacters, astral emoji, and lone surrogates',
      () {
        const patterns = <(String, int)>[
          ('', 0),
          (r'.*+?[(^$|\\)', 12),
          ('😀🚀', 4),
          ('\uD800', 1),
        ];

        for (final (pat, expectedLen) in patterns) {
          final regexRule = _makeRuntimeRule(pat);
          expect(regexRule.pattern, pat);
          expect(regexRule.pattern.length, expectedLen);
          expect(regexRule.pattern.codeUnits, pat.codeUnits);
          expect(regexRule.isLiteral, isFalse);

          final stringRule = _makeRuntimeStringRule(pat);
          expect(stringRule.pattern, pat);
          expect(stringRule.pattern.length, expectedLen);
          expect(stringRule.pattern.codeUnits, pat.codeUnits);
          expect(stringRule.isLiteral, isTrue);
        }
      },
    );

    test(
      'exhaustive switch expressions cover all 4 enums with exact lengths, names, and sequential indices',
      () {
        String modeLabel(ScannerMode m) => switch (m) {
          ScannerMode.code => 'code',
          ScannerMode.table => 'table',
          ScannerMode.regexp => 'regexp',
        };
        expect(ScannerMode.values.length, 3);
        for (var i = 0; i < ScannerMode.values.length; i++) {
          final v = ScannerMode.values[i];
          expect(v.index, i);
          expect(modeLabel(v), v.name);
        }

        String strategyLabel(CodeStrategy s) => switch (s) {
          CodeStrategy.loopSwitch => 'loopSwitch',
          CodeStrategy.nestedIfs => 'nestedIfs',
          CodeStrategy.classSwitch => 'classSwitch',
          CodeStrategy.stateFunctions => 'stateFunctions',
        };
        expect(CodeStrategy.values.length, 4);
        for (var i = 0; i < CodeStrategy.values.length; i++) {
          final v = CodeStrategy.values[i];
          expect(v.index, i);
          expect(strategyLabel(v), v.name);
        }

        String layoutLabel(TableCompression l) => switch (l) {
          TableCompression.auto => 'auto',
          TableCompression.equivalenceStride => 'equivalenceStride',
          TableCompression.rowDisplacement => 'rowDisplacement',
        };
        expect(TableLayout.values.length, 3);
        for (var i = 0; i < TableLayout.values.length; i++) {
          final v = TableLayout.values[i];
          expect(v.index, i);
          expect(layoutLabel(v), v.name);
        }

        String policyLabel(MatchPolicy p) => switch (p) {
          MatchPolicy.longestMatch => 'longestMatch',
          MatchPolicy.leftmostFirst => 'leftmostFirst',
        };
        expect(MatchPolicy.values.length, 2);
        for (var i = 0; i < MatchPolicy.values.length; i++) {
          final v = MatchPolicy.values[i];
          expect(v.index, i);
          expect(policyLabel(v), v.name);
        }
      },
    );

    test(
      'ScannerConfig and ScanRule implement value equality, hashCode, and descriptive toString',
      () {
        final baseCfg = _makeRuntimeConfig();
        final sameCfg = _makeRuntimeConfig();
        expect(identical(baseCfg, sameCfg), isFalse);
        expect(baseCfg == sameCfg, isTrue);
        expect(baseCfg.hashCode, sameCfg.hashCode);
        expect(baseCfg.toString(), contains('ScannerConfig'));
        expect(baseCfg.toString(), contains('code'));
        expect(baseCfg.toString(), contains('1000'));

        expect(baseCfg == _makeRuntimeConfig(mode: ScannerMode.table), isFalse);
        expect(baseCfg == _makeRuntimeConfig(unicode: false), isFalse);
        expect(
          baseCfg ==
              _makeRuntimeConfig(codeStrategy: CodeStrategy.stateFunctions),
          isFalse,
        );
        expect(
          baseCfg ==
              _makeRuntimeConfig(tableLayout: TableLayout.rowDisplacement),
          isFalse,
        );
        expect(baseCfg == _makeRuntimeConfig(maxRepeat: 500), isFalse);
        expect(baseCfg == _makeRuntimeConfig(maxTnfaStates: 10), isFalse);
        expect(baseCfg == _makeRuntimeConfig(maxTdfaStates: 20), isFalse);

        final boundedCfgA = _makeRuntimeConfig(
          maxTnfaStates: 100,
          maxTdfaStates: 100,
        );
        final boundedCfgB = _makeRuntimeConfig(
          maxTnfaStates: 100,
          maxTdfaStates: 100,
        );
        expect(identical(boundedCfgA, boundedCfgB), isFalse);
        expect(boundedCfgA == boundedCfgB, isTrue);
        expect(boundedCfgA.hashCode, boundedCfgB.hashCode);
        expect(
          boundedCfgA ==
              _makeRuntimeConfig(maxTnfaStates: 101, maxTdfaStates: 100),
          isFalse,
        );
        expect(
          boundedCfgA ==
              _makeRuntimeConfig(maxTnfaStates: 100, maxTdfaStates: 101),
          isFalse,
        );
        expect(baseCfg == Object(), isFalse);

        final baseRule = _makeRuntimeRule('foo');
        final sameRule = _makeRuntimeRule('foo');
        expect(identical(baseRule, sameRule), isFalse);
        expect(baseRule == sameRule, isTrue);
        expect(baseRule.hashCode, sameRule.hashCode);
        expect(baseRule.toString(), contains('ScanRule'));
        expect(baseRule.toString(), contains('foo'));

        expect(baseRule == _makeRuntimeRule('bar'), isFalse);
        expect(baseRule == _makeRuntimeStringRule('foo'), isFalse);
        expect(
          baseRule == _makeRuntimeRule('foo', caseSensitive: false),
          isFalse,
        );
        expect(baseRule == _makeRuntimeRule('foo', multiLine: true), isFalse);
        expect(baseRule == _makeRuntimeRule('foo', dotAll: true), isFalse);
        expect(baseRule == Object(), isFalse);

        final baseStrRule = _makeRuntimeStringRule('kw');
        final sameStrRule = _makeRuntimeStringRule('kw');
        expect(identical(baseStrRule, sameStrRule), isFalse);
        expect(baseStrRule == sameStrRule, isTrue);
        expect(baseStrRule.hashCode, sameStrRule.hashCode);
        expect(baseStrRule.toString(), contains('kw'));
        expect(
          baseStrRule == _makeRuntimeStringRule('kw', caseSensitive: false),
          isFalse,
        );
        expect(baseStrRule == Object(), isFalse);
      },
    );

    test(
      'ScannerConfig rejects negative maxRepeat and non-positive maxTnfaStates/maxTdfaStates',
      () {
        final boundMatcher = throwsA(
          anyOf(isA<AssertionError>(), isA<ArgumentError>()),
        );
        expect(() => _makeRuntimeConfig(maxRepeat: -1), boundMatcher);
        expect(() => _makeRuntimeConfig(maxTnfaStates: 0), boundMatcher);
        expect(() => _makeRuntimeConfig(maxTnfaStates: -10), boundMatcher);
        expect(() => _makeRuntimeConfig(maxTdfaStates: 0), boundMatcher);
        expect(() => _makeRuntimeConfig(maxTdfaStates: -10), boundMatcher);
      },
    );
  });

  // =========================================================================
  // Feature #3: Scanner<T> & Scanner<void> Runtime (Tier 2) — 7 tests
  // =========================================================================
  group('Feature #3: Scanner<T> & Scanner<void> Runtime (Tier 2)', () {
    test(
      'empty source "" returns immediate EOF with position 0 on Scanner<T> and Scanner<void>',
      () {
        final pull = _EmptyOrWordPullScanner('');
        expect(pull.position, 0);
        expect(pull.matchStart, 0);
        expect(pull.matchEnd, 0);
        expect(pull.match.text, '');
        expect(pull.match.length, 0);
        expect(pull.scan(), isNull);
        expect(pull.position, 0);

        final sink = _EmptyOrWordSinkScanner('');
        sink.scan();
        expect(sink.seen, isEmpty);
        expect(sink.position, 0);
      },
    );

    test(
      'custom Never onUnmatched override records span and throws custom Exception, while catch-all rule recovers',
      () {
        final uri = Uri.parse('package:example/custom_err.txt');
        final custom = _CustomOnUnmatchedScanner('a!b?c', sourceUrl: uri);
        expect(custom.scan(), 'a');

        try {
          custom.scan();
          fail('Expected _CustomUnmatchedException');
        } on _CustomUnmatchedException catch (e) {
          expect(e.span.start.offset, 1);
          expect(e.span.end.offset, 2);
          expect(e.span.text, '!');
          expect(e.span.sourceUrl, uri);
        }
        expect(custom.recorded.length, 1);
        expect(custom.recorded.single.text, '!');

        final recover = _CatchAllRecoveryScanner('a!b?c', sourceUrl: uri);
        final tokens = <String>[];
        while (true) {
          final tok = recover.scan();
          if (tok == null) {
            break;
          }
          tokens.add(tok);
        }
        expect(tokens, const <String>['a', 'b', 'c']);
        expect(
          recover.badSpans.map((s) => (s.text, s.start.offset, s.end.offset)),
          const <(String, int, int)>[('!', 1, 2), ('?', 3, 4)],
        );
        expect(recover.position, 5);
      },
    );

    test(
      'parseIntCapture handles exact 64-bit signed boundaries and wraps 64-bit overflow into SourceSpanFormatException',
      () {
        final uri = Uri.parse('package:example/bounds.txt');
        const validInputs = <(String, int)>[
          ('0', 0),
          ('-0', 0),
          ('9223372036854775807', 9223372036854775807),
          ('-9223372036854775808', -9223372036854775808),
          ('0x7FFFFFFFFFFFFFFF', 9223372036854775807),
          ('-0x8000000000000000', -9223372036854775808),
        ];
        final validSource = validInputs.map((e) => e.$1).join(' ');
        final validScanner = _BoundsTestScanner(validSource, sourceUrl: uri);

        var offset = 0;
        for (final (text, expected) in validInputs) {
          final end = offset + text.length;
          expect(validScanner.parseSlice(text, offset, end), expected);
          offset = end + 1;
        }

        const overflowInputs = <String>[
          '9223372036854775808',
          '-9223372036854775809',
          '999999999999999999999999999',
          '0x10000000000000000',
          '-0x8000000000000001',
        ];
        final overflowSource = 'prefix ${overflowInputs.join(' ')} suffix';
        final overflowScanner = _BoundsTestScanner(
          overflowSource,
          sourceUrl: uri,
        );

        var pos = 'prefix '.length;
        for (final bad in overflowInputs) {
          final start = pos;
          final end = start + bad.length;
          expectSourceSpanFormatException(
            () => overflowScanner.parseSlice(bad, start, end),
            expectedOffset: start,
            expectedLength: bad.length,
          );
          try {
            overflowScanner.parseSlice(bad, start, end);
            fail('Expected SourceSpanFormatException for $bad');
          } on SourceSpanFormatException catch (e) {
            expect(e.message, isNotEmpty);
            expect(e.span, isNotNull);
            expect(e.span!.start.offset, start);
            expect(e.span!.end.offset, end);
            expect(e.span!.text, bad);
            expect(e.span!.sourceUrl, uri);
          }
          pos = end + 1;
        }
      },
    );

    test(
      'parseIntCapture rejects invalid numeric text with SourceSpanFormatException at exact capture span',
      () {
        final uri = Uri.parse('package:example/bad_ints.txt');
        const source = 'pre abc 12.3 0xZZ + - 0x end';
        final scanner = _BoundsTestScanner(source, sourceUrl: uri);

        final cases = <(String, int, int)>[
          ('', 0, 0),
          ('', source.length, source.length),
          ('abc', 4, 7),
          ('12.3', 8, 12),
          ('0xZZ', 13, 17),
          ('+', 18, 19),
          ('-', 20, 21),
          ('0x', 22, 24),
        ];

        for (final (text, start, end) in cases) {
          try {
            scanner.parseSlice(text, start, end);
            fail(
              'Expected SourceSpanFormatException for "$text" at $start..$end',
            );
          } on SourceSpanFormatException catch (e) {
            expect(e.message, isNotEmpty);
            expect(e.span, isNotNull);
            expect(e.span!.start.offset, start);
            expect(e.span!.end.offset, end);
            expect(e.span!.text, source.substring(start, end));
            expect(e.span!.sourceUrl, uri);
          }
        }
      },
    );

    test(
      'repeated scan() after EOF stays idempotent and file getter caches identical SourceFile',
      () {
        final pull = _EmptyOrWordPullScanner('hi');
        expect(pull.scan(), 'hi');
        expect(pull.position, 2);
        for (var i = 0; i < 5; i++) {
          expect(pull.scan(), isNull);
          expect(pull.position, 2);
        }
        expect(identical(pull.file, pull.file), isTrue);
        expect(identical(pull.match.file, pull.file), isTrue);

        final sink = _EmptyOrWordSinkScanner('hi');
        sink.scan();
        expect(sink.seen, const <String>['hi']);
        expect(sink.position, 2);
        sink.scan();
        expect(sink.seen, const <String>['hi']);
        expect(sink.position, 2);
        expect(identical(sink.file, sink.file), isTrue);
      },
    );

    test(
      'source_span 1.10.2 bare-CR error span safety for onUnmatched and parseIntCapture',
      () {
        final uri = Uri.parse('package:example/cr_err.txt');

        // Note: Upstream package:source_span 1.10.2 throws RangeError inside
        // Highlighter if .highlight() or .toString() is called on a span ending
        // right after bare \r. Inspect e.message and e.span offsets/text safely.
        final s1 = _BoundsTestScanner('a\r', sourceUrl: uri);
        var caught = false;
        try {
          s1.triggerUnmatched(1, 2);
        } on SourceSpanFormatException catch (e) {
          caught = true;
          expect(e.message, 'Unexpected character');
          expect(e.span, isNotNull);
          expect(e.span!.start.offset, 1);
          expect(e.span!.end.offset, 2);
          expect(e.span!.length, 1);
          expect(e.span!.text, '\r');
          expect(e.span!.sourceUrl, uri);
        }
        expect(caught, isTrue);

        const overflowCr = '999999999999999999999999\r';
        final s2 = _BoundsTestScanner(overflowCr, sourceUrl: uri);
        try {
          s2.parseSlice(overflowCr, 0, overflowCr.length);
          fail('Expected SourceSpanFormatException');
        } on SourceSpanFormatException catch (e) {
          expect(e.message, isNotEmpty);
          expect(e.span, isNotNull);
          expect(e.span!.start.offset, 0);
          expect(e.span!.end.offset, 25);
          expect(e.span!.length, 25);
          expect(e.span!.text, overflowCr);
          expect(e.span!.sourceUrl, uri);
        }

        final s3 = _BoundsTestScanner('x\r', sourceUrl: uri);
        try {
          s3.parseSlice('\r', 1, 2);
          fail('Expected SourceSpanFormatException');
        } on SourceSpanFormatException catch (e) {
          expect(e.message, isNotEmpty);
          expect(e.span, isNotNull);
          expect(e.span!.start.offset, 1);
          expect(e.span!.end.offset, 2);
          expect(e.span!.length, 1);
          expect(e.span!.text, '\r');
          expect(e.span!.sourceUrl, uri);
        }
      },
    );

    test(
      'UTF-16 astral emoji match spans and setMatchRange boundary invariants',
      () {
        final scanner = _BoundsTestScanner('a😀b🚀');
        expect(scanner.source.length, 6);

        scanner.applyMatchRange(1, 3);
        expect(scanner.matchStart, 1);
        expect(scanner.matchEnd, 3);
        expect(scanner.match.length, 2);
        expect(scanner.match.text, '😀');

        scanner.applyMatchRange(4, 6);
        expect(scanner.matchStart, 4);
        expect(scanner.matchEnd, 6);
        expect(scanner.match.length, 2);
        expect(scanner.match.text, '🚀');

        scanner.applyMatchRange(0, 0);
        expect(scanner.match.length, 0);
        expect(scanner.match.text, '');

        scanner.applyMatchRange(6, 6);
        expect(scanner.matchStart, 6);
        expect(scanner.matchEnd, 6);
        expect(scanner.match.text, '');

        final boundMatcher = throwsA(
          anyOf(isA<AssertionError>(), isA<RangeError>()),
        );
        expect(() => scanner.applyMatchRange(-1, 1), boundMatcher);
        expect(() => scanner.applyMatchRange(3, 2), boundMatcher);
        expect(() => scanner.applyMatchRange(0, 7), boundMatcher);
      },
    );
  });

  // =========================================================================
  // Feature #4: Lazy SourceSpan Boundaries (Tier 2) — 8 tests
  // =========================================================================
  group('Feature #4: Lazy SourceSpan Boundaries (Tier 2)', () {
    test(
      'empty file "" parity across all SourceFile, FileLocation, and FileSpan APIs',
      () {
        final urls = <Uri?>[null, Uri.parse('empty.dart')];
        for (final url in urls) {
          final lazy = createLazySourceFile('', url: url);
          final eager = SourceFile.fromString('', url: url);

          expect(lazy.length, 0);
          expect(lazy.codeUnits, isEmpty);
          expect(lazy.lines, 1);
          expect(lazy.getText(0), '');
          expect(lazy.getText(0, 0), '');
          expect(lazy.getLine(0), 0);
          expect(lazy.getColumn(0), 0);
          expect(lazy.getColumn(0, line: 0), 0);
          expect(lazy.getOffset(0), 0);
          expect(lazy.getOffset(0, 0), 0);

          final loc = lazy.location(0);
          expect(loc.offset, 0);
          expect(loc.line, 0);
          expect(loc.column, 0);
          expect(loc.toolString, eager.location(0).toolString);
          expect(loc.distance(loc), 0);
          expect(loc.compareTo(loc), 0);

          final s0 = lazy.span(0);
          final s00 = lazy.span(0, 0);
          final ps = loc.pointSpan();
          final e00 = eager.span(0, 0);

          expect(s0, s00);
          expect(s00, ps);
          expect(s00.text, '');
          expect(s00.length, 0);
          expect(s00.context, '');
          expect(s00.context, e00.context);
          expect(s00.highlight(), e00.highlight());
          expect(s00.message('EOF'), e00.message('EOF'));
          expect(s00.expand(s00), s00);
          expect(s00.union(s00), s00);
          expect(s00.subspan(0, 0), s00);

          expect(() => lazy.getLine(1), throwsRangeError);
          expect(() => lazy.getColumn(1), throwsRangeError);
          expect(() => lazy.getOffset(0, 1), throwsRangeError);
          expect(() => lazy.getOffset(1), throwsRangeError);
          expect(() => lazy.location(1), throwsRangeError);
          expect(() => lazy.span(0, 1), throwsRangeError);
          expect(() => lazy.span(-1, 0), throwsRangeError);
          expect(() => lazy.span(1), throwsArgumentError);
        }
      },
    );

    test(
      'exhaustive mixed line endings (LF, CRLF, standalone CR, consecutive, trailing, and U+2028/U+2029)',
      () {
        const corpus = <String>[
          '\n',
          '\r',
          '\r\n',
          'a\nb',
          'a\r\nb',
          'a\rb',
          'a\n',
          'a\r\n',
          'a\r',
          '\r\r',
          '\n\r',
          '\r\n\r\n',
          '\r\r\n',
          '\n\r\n\r',
          'line0\nline1\r\nline2\rline3\r\rline5\n\rline7\r\n\r\n',
          'a\u2028b\u2029c',
        ];

        for (final src in corpus) {
          final lazy = createLazySourceFile(src);
          final eager = SourceFile.fromString(src);
          _expectLineColumnParity(lazy, eager, src);
        }

        // Explicit spot checks for subtle line-ending rules.
        final crlf = createLazySourceFile('a\r\nb');
        expect(crlf.lines, 2);
        expect((crlf.getLine(1), crlf.getColumn(1)), (0, 1));
        expect((crlf.getLine(2), crlf.getColumn(2)), (0, 2));
        expect((crlf.getLine(3), crlf.getColumn(3)), (1, 0));

        expect(createLazySourceFile('\r\r').lines, 3);
        expect(createLazySourceFile('\n\r').lines, 3);

        final crCrlf = createLazySourceFile('\r\r\n');
        expect(crCrlf.lines, 3);
        expect((crCrlf.getLine(1), crCrlf.getColumn(1)), (1, 0));
        expect((crCrlf.getLine(2), crCrlf.getColumn(2)), (1, 1));
        expect((crCrlf.getLine(3), crCrlf.getColumn(3)), (2, 0));

        expect(createLazySourceFile('a\u2028b\u2029c').lines, 1);

        // Bare-\r sub-span text/location/context parity (avoid .highlight()/
        // .message()/.toString() due to upstream source_span 1.10.2 Highlighter bug).
        const bareCr = 'ab\rcd\r\ref\r';
        final lazyCr = createLazySourceFile(bareCr);
        final eagerCr = SourceFile.fromString(bareCr);
        for (var a = 0; a <= bareCr.length; a++) {
          for (var b = a; b <= bareCr.length; b++) {
            final ls = lazyCr.span(a, b);
            final es = eagerCr.span(a, b);
            expect(ls.text, es.text);
            expect(ls.start.line, es.start.line);
            expect(ls.start.column, es.start.column);
            expect(ls.end.line, es.end.line);
            expect(ls.end.column, es.end.column);
            expect(ls.context, es.context);
          }
        }
      },
    );

    test(
      'zero-upfront-scan invariant: O(1) lazy creation and non-line span ops vs eager SourceFile.fromString',
      () {
        const line = 'const identifier = 1234567890; // comment line\n';
        final smallSource = line * 20;
        final largeSource = line * 85000;
        final url = Uri.parse('file:///large.dart');

        int exerciseNonLineOps(SourceFile f) {
          final s1 = f.span(0, 5);
          final s2 = f.span(5, 16);
          final s3 = f.span(100, 115);
          final expanded = s1.expand(s3);
          final united = s1.union(s2);
          final sub = expanded.subspan(2, 20);
          final loc = f.location(500);
          final pt = loc.pointSpan();
          var acc =
              f.length +
              f.codeUnits.length +
              f.codeUnits[0] +
              f.getText(0, 5).length;
          acc += s1.length + s1.text.length + s1.start.offset + s1.end.offset;
          acc +=
              expanded.length +
              united.length +
              sub.length +
              pt.length +
              loc.offset;
          acc += s1.compareTo(s2) + (s1 == f.span(0, 5) ? 1 : 0) + s1.hashCode;
          return acc;
        }

        // Warm up JIT for both lazy and eager paths.
        var warmupSink = 0;
        for (var i = 0; i < 200; i++) {
          warmupSink += exerciseNonLineOps(
            createLazySourceFile(smallSource, url: url),
          );
          warmupSink += exerciseNonLineOps(
            SourceFile.fromString(smallSource, url: url),
          );
        }
        for (var i = 0; i < 2; i++) {
          warmupSink += exerciseNonLineOps(
            createLazySourceFile(largeSource, url: url),
          );
          warmupSink += exerciseNonLineOps(
            SourceFile.fromString(largeSource, url: url),
          );
        }
        expect(warmupSink, isNot(0));

        // 5 interleaved paired rounds comparing median per-file microseconds.
        const rounds = 5;
        const lazyBatch = 100;
        const eagerBatch = 3;
        final lazyPerFileUs = <double>[];
        final eagerPerFileUs = <double>[];
        var sink = 0;

        for (var r = 0; r < rounds; r++) {
          final swLazy = Stopwatch()..start();
          for (var i = 0; i < lazyBatch; i++) {
            sink += exerciseNonLineOps(
              createLazySourceFile(largeSource, url: url),
            );
          }
          swLazy.stop();
          lazyPerFileUs.add(swLazy.elapsedMicroseconds / lazyBatch);

          final swEager = Stopwatch()..start();
          for (var i = 0; i < eagerBatch; i++) {
            sink += exerciseNonLineOps(
              SourceFile.fromString(largeSource, url: url),
            );
          }
          swEager.stop();
          eagerPerFileUs.add(swEager.elapsedMicroseconds / eagerBatch);
        }
        expect(sink, isNot(0));

        lazyPerFileUs.sort();
        eagerPerFileUs.sort();
        final medianLazyUs = lazyPerFileUs[rounds ~/ 2];
        final medianEagerUs = eagerPerFileUs[rounds ~/ 2];

        expect(
          medianLazyUs * 20,
          lessThan(medianEagerUs),
          reason:
              'Expected lazy ($medianLazyUs us/file) to be >=20x faster than '
              'eager ($medianEagerUs us/file) on ${largeSource.length}-unit input',
        );

        // Bulk single-file span creation & composition without line queries, then lazy resolution.
        final bulkLazy = createLazySourceFile(largeSource, url: url);
        final spans = <FileSpan>[];
        for (var i = 0; i < 5000; i++) {
          final start = i * line.length;
          spans.add(bulkLazy.span(start, start + 5));
        }
        final merged = spans.first.expand(spans.last);
        expect(merged.start.offset, 0);
        expect(merged.end.offset, 4999 * line.length + 5);
        expect(spans[2500].text, 'const');
        expect(bulkLazy.lines, 85001);
        expect(spans[2500].start.line, 2500);
        expect(spans[2500].start.column, 0);
        expect(bulkLazy.getLine(largeSource.length), 85000);
        expect(bulkLazy.getColumn(largeSource.length), 0);
      },
    );

    test(
      'monotonic _cachedLine fast path, backward sweep, and random-access binary search parity across 5,000+ lines',
      () {
        final buf = StringBuffer();
        final lineStarts = <int>[];
        final lineLengths = <int>[];
        for (var i = 0; i < 5000; i++) {
          lineStarts.add(buf.length);
          final len = i % 23;
          for (var j = 0; j < len; j++) {
            buf.writeCharCode(0x61 + (j % 26));
          }
          lineLengths.add(len);
          buf.write(i.isEven ? '\n' : '\r\n');
        }
        final src = buf.toString();
        final lazy = createLazySourceFile(src);
        final eager = SourceFile.fromString(src);
        expect(lazy.lines, 5001);
        expect(eager.lines, 5001);

        void checkOffset(int o) {
          final expLine = eager.getLine(o);
          final expCol = eager.getColumn(o);
          expect(lazy.getLine(o), expLine);
          expect(lazy.getColumn(o), expCol);
          expect(lazy.getOffset(expLine, expCol), o);
          final loc = lazy.location(o);
          expect(loc.line, expLine);
          expect(loc.column, expCol);
        }

        // 1. Monotonic ascending sweep (hits cachedLine and cachedLine + 1).
        for (var l = 0; l < 5000; l++) {
          final start = lineStarts[l];
          final len = lineLengths[l];
          checkOffset(start);
          if (len > 1) {
            checkOffset(start + len ~/ 2);
          }
          checkOffset(start + len);
        }
        checkOffset(src.length);

        // 2. Forward stride-skip (+3, +7, +50 lines).
        for (final stride in const <int>[3, 7, 50]) {
          for (var l = 0; l < 5000; l += stride) {
            final start = lineStarts[l];
            checkOffset(start);
            if (start + 1 <= src.length) {
              checkOffset(start + 1);
            }
          }
        }

        // 3. Strict descending backward sweep across every line boundary.
        checkOffset(src.length);
        for (var l = 4999; l >= 0; l--) {
          final start = lineStarts[l];
          final len = lineLengths[l];
          checkOffset(start + len);
          checkOffset(start);
        }

        // 4. Deterministic LCG pseudo-random jumps + extreme boundaries.
        var state = 42;
        for (var i = 0; i < 2000; i++) {
          state = (state * 1103515245 + 12345) & 0x7FFFFFFF;
          checkOffset(state % (src.length + 1));
          if (i % 500 == 0) {
            checkOffset(0);
            checkOffset(src.length);
            checkOffset(1);
            checkOffset(src.length - 1);
          }
        }
      },
    );

    test('exhaustive out-of-range RangeError and ArgumentError boundaries', () {
      final lf = createLazySourceFile('abc\ndef'); // len = 7, lines = 2
      final crlf = createLazySourceFile('ab\r\ncd'); // len = 6, lines = 2

      // span
      expect(() => lf.span(-1, 0), throwsRangeError);
      expect(() => lf.span(-1), throwsRangeError);
      expect(() => lf.span(0, 8), throwsRangeError);
      expect(() => lf.span(8, 8), throwsRangeError);
      expect(() => lf.span(-2, -1), throwsRangeError);
      expect(() => lf.span(2, 1), throwsArgumentError);
      expect(() => lf.span(8), throwsArgumentError);
      expect(() => lf.span(-1, -2), throwsArgumentError);

      // location
      expect(() => lf.location(-1), throwsRangeError);
      expect(() => lf.location(8), throwsRangeError);

      // getText
      expect(() => lf.getText(-1), throwsRangeError);
      expect(() => lf.getText(2, 1), throwsRangeError);
      expect(() => lf.getText(0, 8), throwsRangeError);
      expect(() => lf.getText(8), throwsRangeError);

      // getLine
      expect(() => lf.getLine(-1), throwsRangeError);
      expect(() => lf.getLine(8), throwsRangeError);

      // getColumn
      expect(() => lf.getColumn(-1), throwsRangeError);
      expect(() => lf.getColumn(8), throwsRangeError);
      expect(() => lf.getColumn(0, line: -1), throwsRangeError);
      expect(() => lf.getColumn(0, line: 2), throwsRangeError);
      expect(() => lf.getColumn(0, line: 1), throwsRangeError);
      expect(() => lf.getColumn(3, line: 1), throwsRangeError);

      // getOffset (valid boundaries + off-by-one throws)
      expect(lf.getOffset(0, 3), 3);
      expect(lf.getOffset(1, 3), 7);
      expect(crlf.getOffset(0, 3), 3);
      expect(() => lf.getOffset(-1), throwsRangeError);
      expect(() => lf.getOffset(2), throwsRangeError);
      expect(() => lf.getOffset(0, -1), throwsRangeError);
      expect(() => lf.getOffset(0, 4), throwsRangeError);
      expect(() => lf.getOffset(1, 4), throwsRangeError);
      expect(() => crlf.getOffset(0, 4), throwsRangeError);

      // subspan
      final s = lf.span(1, 5); // len = 4
      expect(() => s.subspan(-1), throwsRangeError);
      expect(() => s.subspan(5), throwsRangeError);
      expect(() => s.subspan(0, 5), throwsRangeError);
      expect(() => s.subspan(2, 1), throwsRangeError);
      expect(() => s.subspan(-1, 0), throwsRangeError);
    });

    test(
      'mismatched-URL and disjoint ArgumentError guards on expand, union, distance, and compareTo',
      () {
        final fileA = createLazySourceFile(
          'abcdef',
          url: Uri.parse('file:///a.dart'),
        );
        final fileB = createLazySourceFile(
          'abcdef',
          url: Uri.parse('file:///b.dart'),
        );
        final fileNull = createLazySourceFile('abcdef');

        // expand mismatched URL
        expect(
          () => fileA.span(0, 2).expand(fileB.span(0, 2)),
          throwsArgumentError,
        );
        expect(
          () => fileNull.span(0, 2).expand(fileA.span(0, 2)),
          throwsArgumentError,
        );
        expect(
          () => fileA.span(0, 2).expand(fileNull.span(0, 2)),
          throwsArgumentError,
        );

        // union mismatched URL
        expect(
          () => fileA.span(0, 2).union(fileB.span(1, 3)),
          throwsArgumentError,
        );
        expect(
          () => fileNull.span(0, 2).union(fileA.span(1, 3)),
          throwsArgumentError,
        );
        expect(
          () => fileA.span(0, 2).union(fileNull.span(1, 3)),
          throwsArgumentError,
        );
        expect(
          () => fileA
              .span(0, 2)
              .union(
                SourceSpan(fileB.location(1), fileB.location(3), 'bc'),
              ),
          throwsArgumentError,
        );

        // union disjoint (same file)
        expect(
          () => fileA.span(0, 2).union(fileA.span(3, 5)),
          throwsArgumentError,
        );
        expect(
          () => fileA.span(3, 5).union(fileA.span(0, 2)),
          throwsArgumentError,
        );
        expect(
          () => fileA.span(1, 1).union(fileA.span(2, 2)),
          throwsArgumentError,
        );

        // location.distance & location.compareTo mismatched URL
        expect(
          () => fileA.location(0).distance(fileB.location(2)),
          throwsArgumentError,
        );
        expect(
          () => fileNull.location(0).distance(fileA.location(2)),
          throwsArgumentError,
        );
        expect(
          () => fileA.location(0).compareTo(fileB.location(2)),
          throwsArgumentError,
        );
        expect(
          () => fileNull.location(0).compareTo(fileA.location(2)),
          throwsArgumentError,
        );
      },
    );

    test(
      'UTF-16 astral surrogate pairs and lone surrogates: code-unit offsets, columns, pointSpan, and diagnostics',
      () {
        const src = 'a😀b\nc\uD800d\uDC00e\r\n🚀';
        final url = Uri.parse('uni.dart');
        final lazy = createLazySourceFile(src, url: url);
        final eager = SourceFile.fromString(src, url: url);

        expect(lazy.length, 14);
        expect(lazy.codeUnits, src.codeUnits);
        _expectLineColumnParity(lazy, eager, src);

        for (var o = 0; o <= 14; o++) {
          final lp = lazy.location(o).pointSpan();
          final ep = eager.location(o).pointSpan();
          expect(lp.context, ep.context);
          expect(lp.highlight(), ep.highlight());
        }

        const keyRanges = <(int, int)>[
          (1, 3), // full astral emoji 😀
          (1, 2), // split lead 0xD83D
          (2, 3), // split trail 0xDE00
          (6, 7), // lone high 0xD800
          (8, 9), // lone low 0xDC00
          (12, 14), // trailing-line astral 🚀
        ];
        for (final (start, end) in keyRanges) {
          final ls = lazy.span(start, end);
          final es = eager.span(start, end);
          expect(ls.text.codeUnits, es.text.codeUnits);
          expect(ls.length, es.length);
          expect(ls.start.line, es.start.line);
          expect(ls.start.column, es.start.column);
          expect(ls.end.line, es.end.line);
          expect(ls.end.column, es.end.column);
          expect(ls.context, es.context);
          expect(ls.highlight(), es.highlight());
          expect(ls.message('surrogate'), es.message('surrogate'));
        }
      },
    );

    test(
      'explicit getColumn(offset, line:) boundaries and subspan chaining / zero-length edge cases',
      () {
        const src = 'a\n\nbcd\r\nef\n'; // len = 11, lines = 5
        final url = Uri.parse('t.dart');
        final lazy = createLazySourceFile(src, url: url);
        final eager = SourceFile.fromString(src, url: url);

        expect(lazy.length, 11);
        expect(lazy.lines, 5);

        // Part A: explicit getColumn(offset, line:)
        for (var o = 0; o <= 11; o++) {
          final actualLine = eager.getLine(o);
          expect(
            lazy.getColumn(o, line: actualLine),
            eager.getColumn(o, line: actualLine),
          );
        }
        expect(lazy.getColumn(2, line: 1), 0);
        expect(lazy.getColumn(6, line: 2), 3);
        expect(lazy.getColumn(7, line: 2), 4);
        expect(lazy.getColumn(11, line: 4), 0);

        expect(() => lazy.getColumn(1, line: 1), throwsRangeError);
        expect(() => lazy.getColumn(2, line: 2), throwsRangeError);
        expect(() => lazy.getColumn(7, line: 3), throwsRangeError);
        expect(() => lazy.getColumn(10, line: 4), throwsRangeError);

        // Part B: subspan boundaries & 3-level chaining
        final base = lazy.span(2, 10);
        expect(base.subspan(0), base);
        expect(base.subspan(0, 8), base);
        expect(base.subspan(0), isA<FileSpan>());

        final zeroStart = base.subspan(0, 0);
        expect(zeroStart.start.offset, 2);
        expect(zeroStart.end.offset, 2);
        expect(zeroStart.text, '');
        expect(zeroStart.length, 0);
        expect(zeroStart.context, eager.span(2, 2).context);

        final zeroEnd1 = base.subspan(8, 8);
        final zeroEnd2 = base.subspan(8);
        expect(zeroEnd1.start.offset, 10);
        expect(zeroEnd1.end.offset, 10);
        expect(zeroEnd1.text, '');
        expect(zeroEnd1.length, 0);
        expect(zeroEnd2, zeroEnd1);

        final chained = base.subspan(1, 7).subspan(1, 5).subspan(1, 3);
        expect(chained, isA<FileSpan>());
        expect(identical(chained.file, lazy), isTrue);
        expect(chained.start.offset, 5);
        expect(chained.end.offset, 7);
        expect(chained.text, 'd\r');
        expect((chained.start.line, chained.start.column), (2, 2));
        expect((chained.end.line, chained.end.column), (2, 4));
        expect(chained.context, 'bcd\r\n');
        expect(chained.highlight(), eager.span(5, 7).highlight());

        final z = lazy.span(4, 4);
        expect(z.subspan(0, 0), z);
        expect(z.subspan(0), z);
        expect(() => z.subspan(0, 1), throwsRangeError);
        expect(() => z.subspan(1), throwsRangeError);
      },
    );
  });

  // =========================================================================
  // Feature #5: Shared Table Runner Boundaries (Tier 2) — 8 tests
  // =========================================================================
  group('Feature #5: Shared Table Runner Boundaries (Tier 2)', () {
    test(
      'validateScannerTable rejects 15-bit surrogates and > 0x7FFF units while accepting valid 0x7FFF sentinels',
      () {
        final classifier = _buildClassifier(
          classCount: 4,
          singles: const <int, int>{0x61: 2, 0x62: 3},
        );
        final baseSpec = _DfaSpec(
          stateCount: 2,
          classifier: classifier,
          startOfInput: 1,
          afterLineTerminator: 1,
          afterWord: 1,
          afterLeadSurrogate: 1,
          afterNonWord: 1,
          registerCount: 1,
          stateAcceptRule: const <int>[0, 0, 1],
          stateEofAcceptRule: const <int>[0, 0, 1],
          tagCmds: const <List<(int, int, int)>>[
            <(int, int, int)>[],
            <(int, int, int)>[(_opSetPos, 0, 0)],
          ],
          ruleMatchEndReg: Uint16List.fromList(const <int>[0, _sentinel]),
          arcs: const <(int, int), _Arc>{
            (1, 2): _Arc(to: 2, tag: 1),
          },
        );

        final validStride = baseSpec.toEquivalenceStride();
        final validRow = baseSpec.toRowDisplacement();

        // Positive boundary: 0xFFFF sentinels in check & ruleMatchEndReg MUST PASS.
        validateScannerTable(validStride);
        validateScannerTable(validRow);
        expect(validRow.check, contains(_sentinel));
        expect(validStride.ruleMatchEndReg!, contains(_sentinel));

        // 1. asciiEc invalid units
        for (final bad in const <int>[0xD800, 0xDFFF, 0x8000, 0xFFFF]) {
          expect(
            () => validateScannerTable(
              _copyStrideTable(
                validStride,
                asciiEc: _replaceUnit(validStride.asciiEc, 0, bad),
              ),
            ),
            throwsArgumentError,
          );
        }

        // 2. bmpHigh invalid units
        for (final bad in const <int>[0xD800, 0x8000]) {
          expect(
            () => validateScannerTable(
              _copyStrideTable(
                validStride,
                bmpHigh: _replaceUnit(validStride.bmpHigh, 2, bad),
              ),
            ),
            throwsArgumentError,
          );
        }

        // 3. bmpLow invalid units
        for (final bad in const <int>[0xDFFF, 0xFFFF]) {
          expect(
            () => validateScannerTable(
              _copyStrideTable(
                validStride,
                bmpLow: _replaceUnit(validStride.bmpLow, 0, bad),
              ),
            ),
            throwsArgumentError,
          );
        }

        // 4. stateAcceptRule & stateEofAcceptRule invalid units
        for (final bad in const <int>[0xD800, 0x8000]) {
          expect(
            () => validateScannerTable(
              _copyStrideTable(
                validStride,
                stateAcceptRule: _replaceUnit(
                  validStride.stateAcceptRule,
                  1,
                  bad,
                ),
              ),
            ),
            throwsArgumentError,
          );
          expect(
            () => validateScannerTable(
              _copyStrideTable(
                validStride,
                stateEofAcceptRule: _replaceUnit(
                  validStride.stateEofAcceptRule,
                  1,
                  bad,
                ),
              ),
            ),
            throwsArgumentError,
          );
        }

        // 5. trans / nextState / base / defaultState invalid units
        for (final bad in const <int>[0xD800, 0x8000]) {
          expect(
            () => validateScannerTable(
              _copyStrideTable(
                validStride,
                trans: _replaceUnit(validStride.trans, 0, bad),
              ),
            ),
            throwsArgumentError,
          );
          expect(
            () => validateScannerTable(
              _copyRowTable(
                validRow,
                nextState: _replaceUnit(validRow.nextState, 0, bad),
              ),
            ),
            throwsArgumentError,
          );
          expect(
            () => validateScannerTable(
              _copyRowTable(
                validRow,
                base: _replaceUnit(validRow.base, 1, bad),
              ),
            ),
            throwsArgumentError,
          );
          expect(
            () => validateScannerTable(
              _copyRowTable(
                validRow,
                defaultState: _replaceUnit(validRow.defaultState, 1, bad),
              ),
            ),
            throwsArgumentError,
          );
        }

        // 6. tagCmdOffsets & tagCmdOps invalid units
        for (final bad in const <int>[0xD800, 0x8000]) {
          expect(
            () => validateScannerTable(
              _copyStrideTable(
                validStride,
                tagCmdOffsets: _replaceUnit(validStride.tagCmdOffsets!, 0, bad),
              ),
            ),
            throwsArgumentError,
          );
          expect(
            () => validateScannerTable(
              _copyStrideTable(
                validStride,
                tagCmdOps: _replaceUnit(validStride.tagCmdOps!, 0, bad),
              ),
            ),
            throwsArgumentError,
          );
        }

        // 7. ruleMatchEndReg invalid units
        for (final bad in const <int>[0xD800, 0x8000, 0xFFFF]) {
          expect(
            () => validateScannerTable(
              _copyStrideTable(
                validStride,
                ruleMatchEndReg: _replaceUnit(
                  validStride.ruleMatchEndReg!,
                  0,
                  bad,
                ),
              ),
            ),
            throwsArgumentError,
          );
        }
      },
    );

    test(
      'validateScannerTable rejects malformed dimensions, padding, and tag bytecode',
      () {
        final classifier = _buildClassifier(
          classCount: 5,
          singles: const <int, int>{0x61: 2, 0x62: 3, 0x63: 4},
        );
        final spec = _DfaSpec(
          stateCount: 2,
          classifier: classifier,
          startOfInput: 1,
          afterLineTerminator: 1,
          afterWord: 1,
          afterLeadSurrogate: 1,
          afterNonWord: 1,
          registerCount: 2,
          stateAcceptRule: const <int>[0, 0, 1],
          stateEofAcceptRule: const <int>[0, 0, 1],
          tagCmds: const <List<(int, int, int)>>[
            <(int, int, int)>[],
            <(int, int, int)>[(_opSetPos, 0, 0)],
          ],
          arcs: const <(int, int), _Arc>{
            (1, 2): _Arc(to: 2, tag: 1),
          },
        );
        final validStride = spec.toEquivalenceStride();
        final validRow = spec.toRowDisplacement();
        validateScannerTable(validStride);
        validateScannerTable(validRow);

        // 1. asciiEc length != 128
        expect(
          () => validateScannerTable(
            _copyStrideTable(
              validStride,
              asciiEc: validStride.asciiEc.sublist(0, 127),
            ),
          ),
          throwsArgumentError,
        );
        expect(
          () => validateScannerTable(
            _copyStrideTable(
              validStride,
              asciiEc: Uint16List.fromList(<int>[...validStride.asciiEc, 1]),
            ),
          ),
          throwsArgumentError,
        );

        // 2. bmpHigh length != 1024
        expect(
          () => validateScannerTable(
            _copyStrideTable(
              validStride,
              bmpHigh: validStride.bmpHigh.sublist(0, 1023),
            ),
          ),
          throwsArgumentError,
        );
        expect(
          () => validateScannerTable(
            _copyStrideTable(
              validStride,
              bmpHigh: Uint16List.fromList(<int>[...validStride.bmpHigh, 0]),
            ),
          ),
          throwsArgumentError,
        );

        // 3. bmpLow length not a multiple of 64
        expect(
          () => validateScannerTable(
            _copyStrideTable(
              validStride,
              bmpLow: validStride.bmpLow.sublist(0, 63),
            ),
          ),
          throwsArgumentError,
        );
        expect(
          () => validateScannerTable(
            _copyStrideTable(
              validStride,
              bmpLow: Uint16List.fromList(<int>[...validStride.bmpLow, 1]),
            ),
          ),
          throwsArgumentError,
        );

        // 4. Out-of-range bmpHigh block index
        final numBlocks = validStride.bmpLow.length ~/ 64;
        expect(
          () => validateScannerTable(
            _copyStrideTable(
              validStride,
              bmpHigh: _replaceUnit(validStride.bmpHigh, 2, numBlocks),
            ),
          ),
          throwsArgumentError,
        );

        // 5. asciiEc or bmpLow entry >= classCount
        expect(
          () => validateScannerTable(
            _copyStrideTable(
              validStride,
              asciiEc: _replaceUnit(validStride.asciiEc, 0, 5),
            ),
          ),
          throwsArgumentError,
        );
        expect(
          () => validateScannerTable(
            _copyStrideTable(
              validStride,
              bmpLow: _replaceUnit(validStride.bmpLow, 0, 5),
            ),
          ),
          throwsArgumentError,
        );

        // 6. equivalenceStride: strideShift too small (1 << 2 = 4 < 5) & wrong trans.length
        expect(
          () => validateScannerTable(
            _copyStrideTable(
              validStride,
              strideShift: 2,
              startOfInput: 1 << 2,
              trans: Uint16List(3 * 4),
            ),
          ),
          throwsArgumentError,
        );
        expect(
          () => validateScannerTable(
            _copyStrideTable(
              validStride,
              trans: validStride.trans.sublist(
                0,
                validStride.trans.length - 1,
              ),
            ),
          ),
          throwsArgumentError,
        );

        // 7. rowDisplacement: missing K trailing padding & nextState.length != check.length
        var maxBase = 0;
        for (var i = 0; i < validRow.base.length; i++) {
          final b = validRow.base[i];
          if (b > maxBase) {
            maxBase = b;
          }
        }
        final shortLen = maxBase + validRow.classCount - 1;
        expect(
          () => validateScannerTable(
            _copyRowTable(
              validRow,
              check: validRow.check.sublist(0, shortLen),
              nextState: validRow.nextState.sublist(0, shortLen),
            ),
          ),
          throwsArgumentError,
        );
        expect(
          () => validateScannerTable(
            _copyRowTable(
              validRow,
              nextState: validRow.nextState.sublist(
                0,
                validRow.nextState.length - 1,
              ),
            ),
          ),
          throwsArgumentError,
        );

        // 8. Tag bytecode: ops.length % 3 != 0, opKind == 3, dst >= registerCount, copy src >= registerCount
        expect(
          () => validateScannerTable(
            _copyStrideTable(
              validStride,
              tagCmdOps: Uint16List.fromList(const <int>[0, 0]),
            ),
          ),
          throwsArgumentError,
        );
        expect(
          () => validateScannerTable(
            _copyStrideTable(
              validStride,
              tagCmdOps: Uint16List(4),
            ),
          ),
          throwsArgumentError,
        );
        expect(
          () => validateScannerTable(
            _copyStrideTable(
              validStride,
              tagCmdOffsets: Uint16List.fromList(const <int>[0, 0, 1]),
              tagCmdOps: Uint16List.fromList(
                const <int>[3, 0, 0],
              ), // invalid opKind == 3
            ),
          ),
          throwsArgumentError,
        );
        expect(
          () => validateScannerTable(
            _copyStrideTable(
              validStride,
              tagCmdOffsets: Uint16List.fromList(const <int>[0, 0, 1]),
              tagCmdOps: Uint16List.fromList(
                const <int>[0, 2, 0],
              ), // dst=2 >= registerCount=2
            ),
          ),
          throwsArgumentError,
        );
        expect(
          () => validateScannerTable(
            _copyStrideTable(
              validStride,
              tagCmdOffsets: Uint16List.fromList(const <int>[0, 0, 1]),
              tagCmdOps: Uint16List.fromList(
                const <int>[2, 0, 2],
              ), // copy src=2 >= registerCount=2
            ),
          ),
          throwsArgumentError,
        );

        // 9. Out-of-range startStates
        expect(
          () => validateScannerTable(
            _copyStrideTable(
              validStride,
              startOfInput: 3 << validStride.strideShift,
            ),
          ),
          throwsArgumentError,
        );
        expect(
          () => validateScannerTable(
            _copyRowTable(validRow, startOfInput: 3),
          ),
          throwsArgumentError,
        );

        // 10. LA-TDFA acceptance invariants: stateAcceptRule != 0 requires
        // matching stateEofAcceptRule and forbids per-arc transLookaheadRule.
        expect(
          () => validateScannerTable(
            _copyStrideTable(
              validStride,
              stateEofAcceptRule: Uint16List(3),
            ),
          ),
          throwsArgumentError,
        );
        final laConflict = Uint16List(validStride.trans.length);
        laConflict[(2 << validStride.strideShift) | 2] = 1;
        expect(
          () => validateScannerTable(
            ScannerTable.equivalenceStride(
              asciiEc: validStride.asciiEc,
              bmpHigh: validStride.bmpHigh,
              bmpLow: validStride.bmpLow,
              classCount: validStride.classCount,
              strideShift: validStride.strideShift,
              startOfInput: validStride.startOfInput,
              afterLineTerminator: validStride.afterLineTerminator,
              afterWord: validStride.afterWord,
              afterLeadSurrogate: validStride.afterLeadSurrogate,
              afterNonWord: validStride.afterNonWord,
              unicode: validStride.unicode,
              unicodeIgnoreCaseWordBoundary:
                  validStride.unicodeIgnoreCaseWordBoundary,
              needsMarker: validStride.needsMarker,
              isLongestMatch: validStride.isLongestMatch,
              registerCount: validStride.registerCount,
              maxSpecial: validStride.maxSpecial,
              stateAcceptRule: validStride.stateAcceptRule,
              stateAcceptTag: validStride.stateAcceptTag,
              stateEofAcceptRule: validStride.stateEofAcceptRule,
              stateEofAcceptTag: validStride.stateEofAcceptTag,
              trans: validStride.trans,
              transTag: validStride.transTag,
              transLookaheadRule: laConflict,
              tagCmdOffsets: validStride.tagCmdOffsets,
              tagCmdOps: validStride.tagCmdOps,
            ),
          ),
          throwsArgumentError,
        );
      },
    );

    test(
      'start-state saveMarker + EOF double-execution guard with non-idempotent shift-register tag command',
      () {
        final classifier = _buildClassifier(
          classCount: 3,
          singles: const <int, int>{0x61: 2},
        );
        final spec = _DfaSpec(
          stateCount: 2,
          maxSpecialIndex: 1,
          classifier: classifier,
          startOfInput: 1,
          afterLineTerminator: 1,
          afterWord: 1,
          afterLeadSurrogate: 1,
          afterNonWord: 1,
          registerCount: 3,
          needsMarker: true,
          stateAcceptRule: const <int>[0, 1, 0],
          stateAcceptTag: const <int>[0, 1, 0],
          // Per LA-TDFA invariant, s1's EOF accept matches stateAccept; because
          // runTableMatch resets regs to [-1, -1, -1] on entry and cmd 1 is a
          // non-idempotent shift register [r2=r1; r1=r0; r0=pos]:
          // - 0 executions -> [-1, -1, -1]
          // - 1 execution  -> [pos, -1, -1] (expected: EOF skipped on saveMarker)
          // - 2 executions -> [pos, pos, -1] (double-execution bug!)
          stateEofAcceptRule: const <int>[0, 1, 2],
          stateEofAcceptTag: const <int>[0, 1, 2],
          tagCmds: const <List<(int, int, int)>>[
            <(int, int, int)>[],
            <(int, int, int)>[
              (_opCopy, 2, 1),
              (_opCopy, 1, 0),
              (_opSetPos, 0, 0),
            ],
            <(int, int, int)>[(_opSetPos, 2, 0)],
          ],
          arcs: const <(int, int), _Arc>{
            (1, 2): _Arc(to: 2),
          },
        );

        for (final table in <ScannerTable>[
          spec.toEquivalenceStride(),
          spec.toRowDisplacement(),
        ]) {
          validateScannerTable(table);
          final regs = createTableRegisters(table)!;
          final out = createTableMatchOut();

          // Case A: empty string at startPos = 0 -> stale regs reset to -1,
          // cmd 1 runs ONCE ([0, -1, -1]), EOF skipped (NOT [0, 0, -1]).
          regs.setAll(0, const <int>[42, 77, 99]);
          expect(runTableMatch(table, '', 0, regs, out), 0);
          expect(out, const <int>[0, 0]);
          expect(regs, const <int>[0, -1, -1]);

          // Case B: startPos == source.length -> cmd 1 runs ONCE with pos=3
          // ([3, -1, -1], NOT [3, 3, -1]).
          regs.setAll(0, const <int>[42, 77, 99]);
          expect(runTableMatch(table, 'xyz', 3, regs, out), 0);
          expect(out, const <int>[3, 3]);
          expect(regs, const <int>[3, -1, -1]);

          // Case C: 'a' transitions s1 -> s2 (> maxSpecial) -> EOF accept DOES run.
          regs.setAll(0, const <int>[42, 77, 99]);
          expect(runTableMatch(table, 'a', 0, regs, out), 1);
          expect(out, const <int>[0, 1]);
          expect(regs, const <int>[0, -1, 1]);
        }
      },
    );

    test(
      'pre-step lookahead fires BEFORE consuming transTag/nextTag and handles dead lookahead arcs in both layouts',
      () {
        final classifier = _buildClassifier(
          classCount: 6,
          singles: const <int, int>{
            0x61: 2, // 'a'
            0x20: 3, // ' '
            0x21: 4, // '!'
            0x62: 5, // 'b'
          },
        );
        final spec = _DfaSpec(
          stateCount: 4,
          classifier: classifier,
          startOfInput: 1,
          afterLineTerminator: 1,
          afterWord: 1,
          afterLeadSurrogate: 1,
          afterNonWord: 1,
          registerCount: 2,
          needsMarker: true,
          // Per LA-TDFA invariant: s2 uses per-arc lookahead acceptance (so
          // stateAcceptRule[2] == 0), while s4 uses unconditional state-level
          // acceptance (stateAcceptRule[4] == stateEofAcceptRule[4] == 3).
          stateAcceptRule: const <int>[0, 0, 0, 0, 3],
          stateAcceptTag: const <int>[0, 0, 0, 0, 0],
          stateEofAcceptRule: const <int>[0, 0, 0, 0, 3],
          tagCmds: const <List<(int, int, int)>>[
            <(int, int, int)>[],
            <(int, int, int)>[(_opSetPos, 0, 0)],
            <(int, int, int)>[(_opCopy, 1, 0)], // captures pre-step r0 into r1
            <(int, int, int)>[(_opSetNeg, 0, 0)], // destructively clobbers r0
          ],
          arcs: const <(int, int), _Arc>{
            (1, 2): _Arc(to: 2, tag: 1),
            (1, 5): _Arc(to: 4, tag: 1),
            (2, 3): _Arc(to: 3, tag: 3, laRule: 1, laTag: 2),
            (2, 4): _Arc(to: 0, tag: 0, laRule: 2, laTag: 2),
          },
        );

        final strideTable = spec.toEquivalenceStride();
        final rowTable = spec.toRowDisplacement();

        // In rowDisplacement, dead lookahead arc (s2, ec=4 '!') MUST be an
        // owned non-default entry in check[] rather than folded into defaultState.
        final laSlot = rowTable.base[2] + 4;
        expect(rowTable.check[laSlot], 2);
        expect(rowTable.nextLookaheadRule![laSlot], 2);

        for (final table in <ScannerTable>[strideTable, rowTable]) {
          validateScannerTable(table);
          final regs = createTableRegisters(table)!;
          final out = createTableMatchOut();

          // Case A: pre-step lookahead copies r0 (0) -> r1 BEFORE cmd 3 clobbers r0 -> -1.
          for (final input in const <String>['a !', 'a ']) {
            regs.setAll(0, const <int>[99, 99]);
            expect(runTableMatch(table, input, 0, regs, out), 0);
            expect(out, const <int>[0, 1]);
            expect(regs[1], 0);
            expect(regs[0], -1);
          }

          // Case B: dead arc with laRule=2 (Rule 1) fires pre-step lookahead and breaks cleanly.
          regs.setAll(0, const <int>[99, 99]);
          expect(runTableMatch(table, 'a!', 0, regs, out), 1);
          expect(out, const <int>[0, 1]);
          expect(regs[1], 0);

          // Case C: dead arc without lookahead on lookahead-only state s2 fails (-1).
          regs.setAll(0, const <int>[99, 99]);
          expect(runTableMatch(table, 'a?', 0, regs, out), -1);

          // Case D: non-lookahead accepting state s4 accepts Rule 2 on dead arc & EOF.
          regs.setAll(0, const <int>[99, 99]);
          expect(runTableMatch(table, 'b?', 0, regs, out), 2);
          expect(out, const <int>[0, 1]);
          expect(runTableMatch(table, 'b', 0, regs, out), 2);
          expect(out, const <int>[0, 1]);
        }
      },
    );

    test(
      'sticky unicode: true runTableMatch surrogate pair step-back vs runTableMatchAt and unicode: false',
      () {
        final classifier = _buildClassifier(
          classCount: 5,
          singles: const <int, int>{
            0xD83D: 2, // lead surrogate
            0xDE00: 3, // trail surrogate
            0x61: 4, // 'a'
          },
        );

        // Table A: matches full surrogate pair from non-afterLeadSurrogate starts.
        final specA = _DfaSpec(
          stateCount: 4,
          classifier: classifier,
          startOfInput: 1,
          afterLineTerminator: 1,
          afterWord: 1,
          afterLeadSurrogate: 4,
          afterNonWord: 1,
          unicode: true,
          stateAcceptRule: const <int>[0, 0, 0, 1, 0],
          stateEofAcceptRule: const <int>[0, 0, 0, 1, 0],
          arcs: const <(int, int), _Arc>{
            (1, 2): _Arc(to: 2),
            (2, 3): _Arc(to: 3),
          },
        );

        final specANonUni = _DfaSpec(
          stateCount: 4,
          classifier: classifier,
          startOfInput: 1,
          afterLineTerminator: 1,
          afterWord: 1,
          afterLeadSurrogate: 4,
          afterNonWord: 1,
          unicode: false,
          stateAcceptRule: const <int>[0, 0, 0, 1, 0],
          stateEofAcceptRule: const <int>[0, 0, 0, 1, 0],
          arcs: const <(int, int), _Arc>{
            (1, 2): _Arc(to: 2),
            (2, 3): _Arc(to: 3),
          },
        );

        // Table B: matches lone trail surrogate ONLY from afterLeadSurrogate.
        final specB = _DfaSpec(
          stateCount: 3,
          classifier: classifier,
          startOfInput: 1,
          afterLineTerminator: 1,
          afterWord: 1,
          afterLeadSurrogate: 2,
          afterNonWord: 1,
          unicode: true,
          stateAcceptRule: const <int>[0, 0, 0, 1],
          stateEofAcceptRule: const <int>[0, 0, 0, 1],
          arcs: const <(int, int), _Arc>{
            (2, 3): _Arc(to: 3),
          },
        );

        // Table C: matches lead surrogate + 'a' (non-pair) from startOfInput only.
        final specC = _DfaSpec(
          stateCount: 4,
          classifier: classifier,
          startOfInput: 1,
          afterLineTerminator: 4,
          afterWord: 4,
          afterLeadSurrogate: 4,
          afterNonWord: 4,
          unicode: true,
          stateAcceptRule: const <int>[0, 0, 0, 1, 0],
          stateEofAcceptRule: const <int>[0, 0, 0, 1, 0],
          arcs: const <(int, int), _Arc>{
            (1, 2): _Arc(to: 2),
            (2, 4): _Arc(to: 3),
          },
        );

        ScannerTable buildTable(_DfaSpec spec, bool isRowDisplacement) {
          final table = isRowDisplacement
              ? spec.toRowDisplacement()
              : spec.toEquivalenceStride();
          validateScannerTable(table);
          return table;
        }

        final out = createTableMatchOut();
        for (final isRowDisplacement in const <bool>[false, true]) {
          final tableA = buildTable(specA, isRowDisplacement);
          final tableANonUni = buildTable(specANonUni, isRowDisplacement);
          final tableB = buildTable(specB, isRowDisplacement);
          final tableC = buildTable(specC, isRowDisplacement);
          final layout = 'isRowDisplacement=$isRowDisplacement';

          // Case A: step-back succeeds on surrogate pair.
          expect(
            runTableMatch(tableA, '\uD83D\uDE00', 1, null, out),
            0,
            reason: layout,
          );
          expect(out, const <int>[0, 2], reason: layout);
          expect(
            runTableMatch(tableA, 'a\uD83D\uDE00', 2, null, out),
            0,
            reason: layout,
          );
          expect(out, const <int>[1, 3], reason: layout);

          // Case B: step-back fails -> falls back to startPos with afterLeadSurrogate.
          expect(
            runTableMatch(tableB, '\uD83D\uDE00', 1, null, out),
            0,
            reason: layout,
          );
          expect(out, const <int>[1, 2], reason: layout);
          expect(
            runTableMatch(tableB, 'a\uD83D\uDE00', 2, null, out),
            0,
            reason: layout,
          );
          expect(out, const <int>[2, 3], reason: layout);

          // Case C: runTableMatchAt never steps back.
          expect(
            runTableMatchAt(tableA, '\uD83D\uDE00', 1, null, out),
            -1,
            reason: layout,
          );

          // Case D: unicode: false never steps back.
          expect(
            runTableMatch(tableANonUni, '\uD83D\uDE00', 1, null, out),
            -1,
            reason: layout,
          );

          // Case E: non-pair ("\uD83Da" at startPos=1) does NOT step back.
          expect(
            runTableMatch(tableC, '\uD83Da', 1, null, out),
            -1,
            reason: layout,
          );
        }
      },
    );

    test('no-match (-1) boundary conditions and matchOut buffer reuse', () {
      final classifier = _buildClassifier(
        classCount: 4,
        singles: const <int, int>{0x61: 2, 0x62: 3},
      );
      final spec = _DfaSpec(
        stateCount: 3,
        classifier: classifier,
        startOfInput: 1,
        afterLineTerminator: 1,
        afterWord: 0, // DEAD start state (simulating ^ab)
        afterLeadSurrogate: 1,
        afterNonWord: 1,
        stateAcceptRule: const <int>[0, 0, 0, 1],
        stateEofAcceptRule: const <int>[0, 0, 0, 1],
        arcs: const <(int, int), _Arc>{
          (1, 2): _Arc(to: 2),
          (2, 3): _Arc(to: 3),
        },
      );

      for (final table in <ScannerTable>[
        spec.toEquivalenceStride(),
        spec.toRowDisplacement(),
      ]) {
        validateScannerTable(table);
        final out = createTableMatchOut();

        expect(runTableMatch(table, '', 0, null, out), -1);
        expect(runTableMatch(table, 'z', 0, null, out), -1);
        expect(runTableMatch(table, 'ax', 0, null, out), -1);
        expect(runTableMatch(table, 'a', 0, null, out), -1);
        expect(runTableMatch(table, 'ab', 2, null, out), -1);
        expect(runTableMatch(table, 'xab', 1, null, out), -1);

        // Reusing the exact same matchOut buffer succeeds cleanly after -1.
        expect(runTableMatch(table, 'ab', 0, null, out), 0);
        expect(out, const <int>[0, 2]);
      }
    });

    test(
      'longestMatch effective-end and candRule <= bestRule tie-breaking with competing trailing-lookahead rules',
      () {
        final classifier = _buildClassifier(
          classCount: 5,
          singles: const <int, int>{0x61: 2, 0x62: 3, 0x63: 4},
        );

        // Subcase A: Rule 0 = a(?=bb) (candEnd=1 at pos=3) vs Rule 1 = ab (bestEnd=2 at pos=2).
        final specA = _DfaSpec(
          stateCount: 4,
          maxSpecialIndex: 1,
          classifier: classifier,
          startOfInput: 2,
          afterLineTerminator: 2,
          afterWord: 2,
          afterLeadSurrogate: 2,
          afterNonWord: 2,
          registerCount: 1,
          needsMarker: true,
          isLongestMatch: true,
          stateAcceptRule: const <int>[0, 2, 0, 0, 1],
          stateEofAcceptRule: const <int>[0, 2, 0, 0, 1],
          tagCmds: const <List<(int, int, int)>>[
            <(int, int, int)>[],
            <(int, int, int)>[(_opSetPos, 0, 0)],
          ],
          ruleMatchEndReg: Uint16List.fromList(const <int>[0, _sentinel]),
          arcs: const <(int, int), _Arc>{
            (2, 2): _Arc(to: 3),
            (3, 3): _Arc(to: 1, tag: 1),
            (1, 3): _Arc(to: 4),
          },
        );
        for (final table in <ScannerTable>[
          specA.toEquivalenceStride(),
          specA.toRowDisplacement(),
        ]) {
          validateScannerTable(table);
          final regs = createTableRegisters(table)!;
          final out = createTableMatchOut();
          expect(runTableMatch(table, 'abb', 0, regs, out), 1);
          expect(out, const <int>[0, 2]);
        }

        // Subcase B1: equal effective end 2 == 2, lower candRule=0 <= bestRule=1 WINS.
        final specB1 = _DfaSpec(
          stateCount: 4,
          maxSpecialIndex: 1,
          classifier: classifier,
          startOfInput: 2,
          afterLineTerminator: 2,
          afterWord: 2,
          afterLeadSurrogate: 2,
          afterNonWord: 2,
          registerCount: 1,
          needsMarker: true,
          isLongestMatch: true,
          stateAcceptRule: const <int>[0, 2, 0, 0, 1],
          stateEofAcceptRule: const <int>[0, 2, 0, 0, 1],
          tagCmds: const <List<(int, int, int)>>[
            <(int, int, int)>[],
            <(int, int, int)>[(_opSetPos, 0, 0)],
          ],
          ruleMatchEndReg: Uint16List.fromList(const <int>[0, _sentinel]),
          arcs: const <(int, int), _Arc>{
            (2, 2): _Arc(to: 3),
            (3, 3): _Arc(to: 1),
            (1, 4): _Arc(to: 4, tag: 1),
          },
        );
        for (final table in <ScannerTable>[
          specB1.toEquivalenceStride(),
          specB1.toRowDisplacement(),
        ]) {
          validateScannerTable(table);
          final regs = createTableRegisters(table)!;
          final out = createTableMatchOut();
          expect(runTableMatch(table, 'abc', 0, regs, out), 0);
          expect(out, const <int>[0, 2]);
        }

        // Subcase B2: equal effective end 2 == 2, higher candRule=1 > bestRule=0 LOSES.
        final specB2 = _DfaSpec(
          stateCount: 4,
          maxSpecialIndex: 1,
          classifier: classifier,
          startOfInput: 2,
          afterLineTerminator: 2,
          afterWord: 2,
          afterLeadSurrogate: 2,
          afterNonWord: 2,
          registerCount: 1,
          needsMarker: true,
          isLongestMatch: true,
          stateAcceptRule: const <int>[0, 1, 0, 0, 2],
          stateEofAcceptRule: const <int>[0, 1, 0, 0, 2],
          tagCmds: const <List<(int, int, int)>>[
            <(int, int, int)>[],
            <(int, int, int)>[(_opSetPos, 0, 0)],
          ],
          ruleMatchEndReg: Uint16List.fromList(const <int>[_sentinel, 0]),
          arcs: const <(int, int), _Arc>{
            (2, 2): _Arc(to: 3),
            (3, 3): _Arc(to: 1),
            (1, 4): _Arc(to: 4, tag: 1),
          },
        );
        for (final table in <ScannerTable>[
          specB2.toEquivalenceStride(),
          specB2.toRowDisplacement(),
        ]) {
          validateScannerTable(table);
          final regs = createTableRegisters(table)!;
          final out = createTableMatchOut();
          expect(runTableMatch(table, 'abc', 0, regs, out), 0);
          expect(out, const <int>[0, 2]);
        }

        // Subcase C1: same-rule candRule==bestRule==0 updates captures on
        // candEnd==bestEnd (tested for both 2-rule and 1-rule ruleMatchEndReg
        // tables so live multi-rule effective-end tie-breaking is exercised).
        for (final matchEndSpec in <Uint16List>[
          Uint16List.fromList(const <int>[0, _sentinel]),
          Uint16List.fromList(const <int>[0]),
        ]) {
          final specC1 = _DfaSpec(
            stateCount: 4,
            maxSpecialIndex: 1,
            classifier: classifier,
            startOfInput: 2,
            afterLineTerminator: 2,
            afterWord: 2,
            afterLeadSurrogate: 2,
            afterNonWord: 2,
            registerCount: 2,
            needsMarker: true,
            isLongestMatch: true,
            stateAcceptRule: const <int>[0, 1, 0, 0, 1],
            stateAcceptTag: const <int>[0, 1, 0, 0, 2],
            stateEofAcceptRule: const <int>[0, 1, 0, 0, 1],
            stateEofAcceptTag: const <int>[0, 1, 0, 0, 2],
            tagCmds: const <List<(int, int, int)>>[
              <(int, int, int)>[],
              <(int, int, int)>[(_opSetPos, 0, 0), (_opSetPos, 1, 0)],
              <(int, int, int)>[(_opSetPos, 1, 0)],
            ],
            ruleMatchEndReg: matchEndSpec,
            arcs: const <(int, int), _Arc>{
              (2, 2): _Arc(to: 3),
              (3, 3): _Arc(to: 1),
              (1, 4): _Arc(to: 4),
            },
          );
          for (final table in <ScannerTable>[
            specC1.toEquivalenceStride(),
            specC1.toRowDisplacement(),
          ]) {
            validateScannerTable(table);
            final regs = createTableRegisters(table)!;
            final out = createTableMatchOut();
            final ctx =
                'C1 ruleMatchEndReg.length=${matchEndSpec.length}, '
                'isRowDisplacement=${table.isRowDisplacement}';
            expect(runTableMatch(table, 'abc', 0, regs, out), 0, reason: ctx);
            expect(out, const <int>[0, 2], reason: ctx);
            expect(regs, const <int>[2, 3], reason: ctx);
          }
        }

        // Subcase C2: same-rule candEnd=1 < bestEnd=2 MUST NOT shrink bestEnd
        // (tested for both 2-rule and 1-rule ruleMatchEndReg tables).
        for (final matchEndSpec in <Uint16List>[
          Uint16List.fromList(const <int>[0, _sentinel]),
          Uint16List.fromList(const <int>[0]),
        ]) {
          final specC2 = _DfaSpec(
            stateCount: 4,
            maxSpecialIndex: 1,
            classifier: classifier,
            startOfInput: 2,
            afterLineTerminator: 2,
            afterWord: 2,
            afterLeadSurrogate: 2,
            afterNonWord: 2,
            registerCount: 2,
            needsMarker: true,
            isLongestMatch: true,
            stateAcceptRule: const <int>[0, 1, 0, 0, 1],
            stateAcceptTag: const <int>[0, 2, 0, 0, 0],
            stateEofAcceptRule: const <int>[0, 1, 0, 0, 1],
            stateEofAcceptTag: const <int>[0, 2, 0, 0, 0],
            tagCmds: const <List<(int, int, int)>>[
              <(int, int, int)>[],
              <(int, int, int)>[(_opSetPos, 1, 0)],
              <(int, int, int)>[(_opSetPos, 0, 0)],
              <(int, int, int)>[(_opCopy, 0, 1)],
            ],
            ruleMatchEndReg: matchEndSpec,
            arcs: const <(int, int), _Arc>{
              (2, 2): _Arc(to: 3),
              (3, 3): _Arc(to: 1, tag: 1),
              (1, 4): _Arc(to: 4, tag: 3),
            },
          );
          for (final table in <ScannerTable>[
            specC2.toEquivalenceStride(),
            specC2.toRowDisplacement(),
          ]) {
            validateScannerTable(table);
            final regs = createTableRegisters(table)!;
            final out = createTableMatchOut();
            expect(
              runTableMatch(table, 'abc', 0, regs, out),
              0,
              reason:
                  'ruleMatchEndReg.length=${matchEndSpec.length}, '
                  'isRowDisplacement=${table.isRowDisplacement}',
            );
            expect(
              out,
              const <int>[0, 2],
              reason:
                  'ruleMatchEndReg.length=${matchEndSpec.length}, '
                  'isRowDisplacement=${table.isRowDisplacement}',
            );
            expect(
              regs[0],
              2,
              reason:
                  'bestRegs restoration: '
                  'ruleMatchEndReg.length=${matchEndSpec.length}, '
                  'isRowDisplacement=${table.isRowDisplacement}',
            );
          }
        }
      },
    );

    test(
      'leftmostFirst vs longestMatch, non-saveMarker EOF start, and extreme BMP 0x0000..0xFFFF boundaries',
      () {
        // Part A: isLongestMatch: false vs true on competing lookahead table.
        final cA = _buildClassifier(
          classCount: 4,
          singles: const <int, int>{0x61: 2, 0x62: 3},
        );
        ScannerTable buildPolicyTable({required bool isLongestMatch}) =>
            _DfaSpec(
              stateCount: 4,
              maxSpecialIndex: 1,
              classifier: cA,
              startOfInput: 2,
              afterLineTerminator: 2,
              afterWord: 2,
              afterLeadSurrogate: 2,
              afterNonWord: 2,
              registerCount: 1,
              needsMarker: true,
              isLongestMatch: isLongestMatch,
              stateAcceptRule: const <int>[0, 2, 0, 0, 1],
              stateEofAcceptRule: const <int>[0, 2, 0, 0, 1],
              tagCmds: const <List<(int, int, int)>>[
                <(int, int, int)>[],
                <(int, int, int)>[(_opSetPos, 0, 0)],
              ],
              ruleMatchEndReg: Uint16List.fromList(const <int>[0, _sentinel]),
              arcs: const <(int, int), _Arc>{
                (2, 2): _Arc(to: 3),
                (3, 3): _Arc(to: 1, tag: 1),
                (1, 3): _Arc(to: 4),
              },
            ).toEquivalenceStride();

        final tLongest = buildPolicyTable(isLongestMatch: true);
        final tLeftmost = buildPolicyTable(isLongestMatch: false);
        validateScannerTable(tLongest);
        validateScannerTable(tLeftmost);

        final regsA = createTableRegisters(tLongest)!;
        final outA = createTableMatchOut();
        expect(runTableMatch(tLongest, 'abb', 0, regsA, outA), 1);
        expect(outA, const <int>[0, 2]);

        expect(runTableMatch(tLeftmost, 'abb', 0, regsA, outA), 0);
        expect(outA, const <int>[0, 1]);

        // Part B: extreme BMP code-unit boundaries 0x0000..0xFFFF in both layouts.
        final cBmp = _buildClassifier(
          classCount: 8,
          singles: const <int, int>{
            0x0000: 2,
            0x007F: 3,
            0x0080: 4,
            0x00BF: 5,
            0xFFFE: 6,
            0xFFFF: 7,
          },
        );
        final specBmp = _DfaSpec(
          stateCount: 7,
          classifier: cBmp,
          startOfInput: 1,
          afterLineTerminator: 1,
          afterWord: 1,
          afterLeadSurrogate: 1,
          afterNonWord: 1,
          stateAcceptRule: const <int>[0, 0, 1, 2, 3, 4, 5, 6],
          stateEofAcceptRule: const <int>[0, 0, 1, 2, 3, 4, 5, 6],
          arcs: const <(int, int), _Arc>{
            (1, 2): _Arc(to: 2),
            (1, 3): _Arc(to: 3),
            (1, 4): _Arc(to: 4),
            (1, 5): _Arc(to: 5),
            (1, 6): _Arc(to: 6),
            (1, 7): _Arc(to: 7),
          },
        );
        const bmpCases = <(String, int)>[
          ('\u0000', 0),
          ('\u007F', 1),
          ('\u0080', 2),
          ('\u00BF', 3),
          ('\uFFFE', 4),
          ('\uFFFF', 5),
        ];
        for (final table in <ScannerTable>[
          specBmp.toEquivalenceStride(),
          specBmp.toRowDisplacement(),
        ]) {
          validateScannerTable(table);
          final outB = createTableMatchOut();
          for (final (ch, expectedRule) in bmpCases) {
            expect(runTableMatch(table, ch, 0, null, outB), expectedRule);
            expect(outB, const <int>[0, 1]);
          }
        }

        // Part C: non-saveMarker EOF-accepting start state on "" and startPos == length.
        final cEof = _buildClassifier(classCount: 2);
        final specEof = _DfaSpec(
          stateCount: 1,
          maxSpecialIndex: 0,
          classifier: cEof,
          startOfInput: 1,
          afterLineTerminator: 1,
          afterWord: 1,
          afterLeadSurrogate: 1,
          afterNonWord: 1,
          registerCount: 1,
          stateAcceptRule: const <int>[0, 0],
          stateEofAcceptRule: const <int>[0, 1],
          stateEofAcceptTag: const <int>[0, 1],
          tagCmds: const <List<(int, int, int)>>[
            <(int, int, int)>[],
            <(int, int, int)>[(_opSetPos, 0, 0)],
          ],
          arcs: const <(int, int), _Arc>{},
        );
        for (final table in <ScannerTable>[
          specEof.toEquivalenceStride(),
          specEof.toRowDisplacement(),
        ]) {
          validateScannerTable(table);
          final regsC = createTableRegisters(table)!;
          final outC = createTableMatchOut();

          expect(runTableMatch(table, '', 0, regsC, outC), 0);
          expect(outC, const <int>[0, 0]);
          expect(regsC[0], 0);

          expect(runTableMatch(table, 'abc', 3, regsC, outC), 0);
          expect(outC, const <int>[3, 3]);
          expect(regsC[0], 3);
        }
      },
    );
  });
}
