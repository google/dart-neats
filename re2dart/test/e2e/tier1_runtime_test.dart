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

import 'dart:io';
import 'dart:typed_data';

import 'package:path/path.dart' as p;
import 'package:re2dart/re2dart.dart';
import 'package:source_span/source_span.dart';
import 'package:test/test.dart';

import 'e2e_helpers.dart';

// ---------------------------------------------------------------------------
// Pure-Dart minimal YAML helper (Feature #1 — zero package:yaml dependency)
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

// ---------------------------------------------------------------------------
// Feature #2 static-type helpers
// ---------------------------------------------------------------------------

TableCompression _asTableCompression(TableLayout layout) => layout;

TableLayout _asTableLayout(TableCompression compression) => compression;

// ---------------------------------------------------------------------------
// Feature #3 concrete test Scanner subclasses
// ---------------------------------------------------------------------------

final class _PullWordScanner extends Scanner<String> {
  _PullWordScanner(super.source, {super.sourceUrl});

  @override
  String? scan() {
    while (position < source.length) {
      final c = source.codeUnitAt(position);
      if (c == 0x20 || c == 0x09 || c == 0x0A || c == 0x0D) {
        position++;
        continue;
      }
      final start = position;
      while (position < source.length) {
        final ch = source.codeUnitAt(position);
        if (ch == 0x20 || ch == 0x09 || ch == 0x0A || ch == 0x0D) {
          break;
        }
        position++;
      }
      setMatchRange(start, position);
      return source.substring(start, position);
    }
    return null;
  }
}

final class _SkipTriviaAndNullScanner extends Scanner<String> {
  _SkipTriviaAndNullScanner(super.source);

  void _skipWhitespace() {
    while (position < source.length) {
      final c = source.codeUnitAt(position);
      if (c != 0x20 && c != 0x09 && c != 0x0A && c != 0x0D) {
        break;
      }
      position++;
    }
  }

  String? _wordAction(String word) => word.startsWith('_') ? null : word;

  @override
  String? scan() {
    while (position < source.length) {
      final c = source.codeUnitAt(position);
      if (c == 0x20 || c == 0x09 || c == 0x0A || c == 0x0D) {
        final start = position;
        _skipWhitespace();
        setMatchRange(start, position);
        continue;
      }
      final start = position;
      while (position < source.length) {
        final ch = source.codeUnitAt(position);
        if (ch == 0x20 || ch == 0x09 || ch == 0x0A || ch == 0x0D) {
          break;
        }
        position++;
      }
      setMatchRange(start, position);
      final token = _wordAction(source.substring(start, position));
      if (token != null) {
        return token;
      }
    }
    return null;
  }
}

final class _SinkWordScanner extends Scanner<void> {
  _SinkWordScanner(super.source);

  final List<(String, int, int)> events = <(String, int, int)>[];

  @override
  void scan() {
    while (position < source.length) {
      final c = source.codeUnitAt(position);
      if (c == 0x20 || c == 0x09 || c == 0x0A || c == 0x0D) {
        position++;
        continue;
      }
      final start = position;
      while (position < source.length) {
        final ch = source.codeUnitAt(position);
        if (ch == 0x20 || ch == 0x09 || ch == 0x0A || ch == 0x0D) {
          break;
        }
        position++;
      }
      setMatchRange(start, position);
      events.add((match.text, matchStart, matchEnd));
    }
  }
}

final class _StrictLetterScanner extends Scanner<String> {
  _StrictLetterScanner(super.source, {super.sourceUrl});

  @override
  String? scan() {
    if (position >= source.length) {
      return null;
    }
    final c = source.codeUnitAt(position);
    if ((c >= 0x61 && c <= 0x7A) || (c >= 0x41 && c <= 0x5A)) {
      final start = position;
      position++;
      setMatchRange(start, position);
      return source.substring(start, position);
    }
    onUnmatched(file.span(position, position + 1));
  }
}

final class _IntCaptureScanner extends Scanner<int> {
  _IntCaptureScanner(super.source);

  int parseSlice(String text, int start, int end) =>
      parseIntCapture(text, start, end);

  @override
  int? scan() => null;
}

// ---------------------------------------------------------------------------
// Feature #4 Lazy SourceFile parity helper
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
// Feature #5 Shared 16-bit Table Builder Helpers (Dart ^3.11.0 compliant)
// ---------------------------------------------------------------------------

const _sentinel = 0xFFFF;
const _opSetPos = 0;
const _opSetNeg = 1;
const _opCopy = 2;
const _tagOffsetScale = 1;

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
  List<(int lo, int hi, int ec)> ranges = const <(int, int, int)>[],
  int defaultClass = 1,
}) {
  final unitToEc = List<int>.filled(65536, defaultClass);
  for (final (lo, hi, ec) in ranges) {
    for (var cp = lo; cp <= hi; cp++) {
      unitToEc[cp] = ec;
    }
  }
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
  List<List<(int op, int dst, int src)>> cmds, {
  int offsetScale = _tagOffsetScale,
}) {
  assert(cmds.isNotEmpty && cmds[0].isEmpty);
  final offsets = <int>[];
  final ops = <int>[];
  for (final cmd in cmds) {
    offsets.add(offsetScale == 3 ? ops.length : ops.length ~/ 3);
    for (final (op, dst, src) in cmd) {
      ops
        ..add(op)
        ..add(dst)
        ..add(src);
    }
  }
  offsets.add(offsetScale == 3 ? ops.length : ops.length ~/ 3);
  return (
    offsets: Uint16List.fromList(offsets),
    ops: Uint16List.fromList(ops),
  );
}

final class _Arc {
  const _Arc({
    this.to = 0,
    this.tag = 0,
  });

  final int to;
  final int tag;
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
    this.unicodeIgnoreCaseWordBoundary = false,
    this.needsMarker = false,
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
  final bool unicodeIgnoreCaseWordBoundary;
  final bool needsMarker;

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
    final transTag = hasTransTag ? List<int>.filled(totalSlots, 0) : null;

    for (final entry in arcs.entries) {
      final (s, ec) = entry.key;
      final arc = entry.value;
      final slot = (s << strideShift) | ec;
      trans[slot] = arc.to << strideShift;
      if (transTag != null) {
        transTag[slot] = arc.tag;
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
      unicodeIgnoreCaseWordBoundary: unicodeIgnoreCaseWordBoundary,
      needsMarker: needsMarker,
      isLongestMatch: true,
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
        final pair = (arc.to, arc.tag);
        counts[pair] = (counts[pair] ?? 0) + 1;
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
        if (arc.to != bestPair.$1 || arc.tag != bestPair.$2) {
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

    void ensureCapacity(int length) {
      while (check.length < length) {
        check.add(_sentinel);
        nextState.add(0);
        nextTag.add(0);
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
      unicodeIgnoreCaseWordBoundary: unicodeIgnoreCaseWordBoundary,
      needsMarker: needsMarker,
      isLongestMatch: true,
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
      tagCmdOffsets: bytecode?.offsets,
      tagCmdOps: bytecode?.ops,
      ruleMatchEndReg: ruleMatchEndReg,
    );
  }
}

void _expect15BitSafeTable(ScannerTable table) {
  final fields = <String, Uint16List?>{
    'asciiEc': table.asciiEc,
    'bmpHigh': table.bmpHigh,
    'bmpLow': table.bmpLow,
    'stateAcceptRule': table.stateAcceptRule,
    'stateAcceptTag': table.stateAcceptTag,
    'stateEofAcceptRule': table.stateEofAcceptRule,
    'stateEofAcceptTag': table.stateEofAcceptTag,
    'trans': table.trans,
    'transTag': table.transTag,
    'transLookaheadRule': table.transLookaheadRule,
    'transLookaheadTag': table.transLookaheadTag,
    'base': table.base,
    'check': table.check,
    'nextState': table.nextState,
    'defaultState': table.defaultState,
    'defaultTag': table.defaultTag,
    'nextTag': table.nextTag,
    'nextLookaheadRule': table.nextLookaheadRule,
    'nextLookaheadTag': table.nextLookaheadTag,
    'tagCmdOffsets': table.tagCmdOffsets,
    'tagCmdOps': table.tagCmdOps,
    'ruleMatchEndReg': table.ruleMatchEndReg,
  };
  for (final entry in fields.entries) {
    final s = entry.value;
    if (s == null) {
      continue;
    }
    for (var i = 0; i < s.length; i++) {
      expect(
        s[i],
        lessThanOrEqualTo(0xFFFF),
        reason: '${entry.key}[$i] exceeded 16-bit bound 0xFFFF',
      );
    }
  }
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

void main() {
  // =========================================================================
  // Feature #1: Workspace & Package Setup (Tier 1) — 6 tests
  // =========================================================================
  group('Feature #1: Workspace & Package Setup (Tier 1)', () {
    test(
      're2dart/pubspec.yaml declares package name, workspace resolution, sdk ^3.11.0, and core metadata',
      () {
        final pubspecFile = File(
          p.join(E2eWorkspacePaths.re2dartPackageDir, 'pubspec.yaml'),
        );
        expect(pubspecFile.existsSync(), isTrue);

        final parsed = _parseSimpleYaml(pubspecFile.readAsStringSync());
        expect(parsed.scalars['name'], 're2dart');
        expect(parsed.scalars['resolution'], 'workspace');
        expect(parsed.maps['environment']?['sdk'], '^3.11.0');
        expect(parsed.scalars['description'], isNotNull);
        expect(parsed.scalars['description']!.trim(), isNotEmpty);

        const repoPrefix = 'https://github.com/google/dart-neats';
        expect(parsed.scalars['homepage'], startsWith(repoPrefix));
        expect(parsed.scalars['repository'], startsWith(repoPrefix));
        expect(parsed.scalars['issue_tracker'], startsWith(repoPrefix));
      },
    );

    test(
      'root pubspec.yaml registers re2dart/ in workspace in alphabetical order',
      () {
        final rootPubspecFile = File(
          p.join(E2eWorkspacePaths.workspaceRoot, 'pubspec.yaml'),
        );
        expect(rootPubspecFile.existsSync(), isTrue);

        final parsed = _parseSimpleYaml(rootPubspecFile.readAsStringSync());
        final entries = parsed.lists['workspace'];
        expect(entries, isNotNull);
        expect(entries, contains('re2dart/'));
        expect(entries!.toSet().length, entries.length);

        final sorted = [...entries]..sort();
        expect(entries, sorted);
      },
    );

    test(
      're2dart/pubspec.yaml has zero native-binary/FFI and zero benchmark-only dependencies',
      () {
        final pubspecFile = File(
          p.join(E2eWorkspacePaths.re2dartPackageDir, 'pubspec.yaml'),
        );
        final parsed = _parseSimpleYaml(pubspecFile.readAsStringSync());
        final deps = parsed.maps['dependencies'] ?? const <String, String>{};
        final devDeps =
            parsed.maps['dev_dependencies'] ?? const <String, String>{};
        final depOverrides =
            parsed.maps['dependency_overrides'] ?? const <String, String>{};

        expect(
          deps.keys,
          containsAll(<String>['meta', 'source_span', 'collection']),
        );

        const forbidden = <String>[
          'ffi',
          'ffigen',
          'native_assets',
          'native_assets_cli',
          'hooks',
          'code_assets',
          're2c',
          'bench_press',
        ];
        for (final pkg in forbidden) {
          expect(
            deps.containsKey(pkg),
            isFalse,
            reason: 'dependencies has $pkg',
          );
          expect(
            devDeps.containsKey(pkg),
            isFalse,
            reason: 'dev_dependencies has $pkg',
          );
          expect(
            depOverrides.containsKey(pkg),
            isFalse,
            reason: 'dependency_overrides has $pkg',
          );
        }
      },
    );

    test('re2dart/LICENSE contains Apache License Version 2.0', () {
      final licenseFile = File(
        p.join(E2eWorkspacePaths.re2dartPackageDir, 'LICENSE'),
      );
      expect(licenseFile.existsSync(), isTrue);

      final text = licenseFile.readAsStringSync();
      expect(text.trim(), isNotEmpty);
      expect(text, contains('Apache License'));
      expect(text, contains('Version 2.0, January 2004'));
      expect(text, contains('http://www.apache.org/licenses/'));
      expect(
        text,
        contains(
          'TERMS AND CONDITIONS FOR USE, REPRODUCTION, AND DISTRIBUTION',
        ),
      );
      expect(
        text,
        contains('Licensed under the Apache License, Version 2.0'),
      );
    });

    test(
      'package:re2dart/re2dart.dart barrel has Apache 2.0 header and exports all public runtime symbols',
      () {
        final barrelFile = File(
          p.join(E2eWorkspacePaths.re2dartPackageDir, 'lib', 're2dart.dart'),
        );
        expect(barrelFile.existsSync(), isTrue);

        final text = barrelFile.readAsStringSync();
        expect(text, contains('Copyright 2026 Google LLC'));
        expect(text, contains('Apache License, Version 2.0'));

        final stripped = _stripDartComments(text);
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
            reason: 'Unexpected barrel directive in re2dart.dart: $stmt',
          );
          exportCount++;
        }
        expect(exportCount, greaterThan(0));

        // Verify all 15 public runtime symbols resolve cleanly through the barrel.
        expect(ScannerMode.values, isNotEmpty);
        expect(CodeStrategy.values, isNotEmpty);
        expect(TableLayout.values, isNotEmpty);
        expect(TableCompression.values, isNotEmpty);
        expect(MatchPolicy.values, isNotEmpty);
        expect(const ScannerConfig(), isA<ScannerConfig>());
        expect(const ScanRule('a'), isA<ScanRule>());
        expect(const ScanRule.string('a'), isA<ScanRule>());
        expect(_PullWordScanner('a'), isA<Scanner<String>>());
        expect(createLazySourceFile('a'), isA<SourceFile>());

        final classifier = _buildClassifier(classCount: 2);
        final table = _DfaSpec(
          stateCount: 1,
          classifier: classifier,
          startOfInput: 1,
          afterLineTerminator: 1,
          afterWord: 1,
          afterLeadSurrogate: 1,
          afterNonWord: 1,
          stateAcceptRule: const <int>[0, 1],
          stateEofAcceptRule: const <int>[0, 1],
          arcs: const <(int, int), _Arc>{(1, 1): _Arc(to: 1)},
        ).toEquivalenceStride();
        expect(table, isA<ScannerTable>());
        validateScannerTable(table);
        final regs = createTableRegisters(table);
        final matchOut = createTableMatchOut();
        expect(runTableMatch(table, 'a', 0, regs, matchOut), 0);
        expect(runTableMatchAt(table, 'a', 0, regs, matchOut), 0);
      },
    );

    test(
      'package:re2dart/re2dart.dart compiles cleanly to JavaScript via dart compile js',
      () async {
        final tempDir = Directory.systemTemp.createTempSync(
          're2dart_e2e_js_t1_',
        );
        addTearDown(() {
          if (tempDir.existsSync()) {
            tempDir.deleteSync(recursive: true);
          }
        });

        final entryPath = p.join(tempDir.path, 'portable_entry.dart');
        final outJsPath = p.join(tempDir.path, 'out.js');
        File(entryPath).writeAsStringSync(_portabilityHarnessSource);

        final result = await Process.run(Platform.resolvedExecutable, <String>[
          'compile',
          'js',
          '-O0',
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
        final outFile = File(outJsPath);
        expect(outFile.existsSync(), isTrue);
        expect(outFile.lengthSync(), greaterThan(0));
      },
    );
  });

  // =========================================================================
  // Feature #2: Core Annotations & Enums (Tier 1) — 6 tests
  // =========================================================================
  group('Feature #2: Core Annotations & Enums (Tier 1)', () {
    test('ScannerMode defines code, table, and regexp', () {
      expect(ScannerMode.values, const <ScannerMode>[
        ScannerMode.code,
        ScannerMode.table,
        ScannerMode.regexp,
      ]);
      expect(ScannerMode.values.length, 3);
      expect(
        ScannerMode.values.map((e) => e.name).toList(),
        const <String>['code', 'table', 'regexp'],
      );
    });

    test(
      'CodeStrategy defines loopSwitch, nestedIfs, classSwitch, and stateFunctions',
      () {
        expect(CodeStrategy.values, const <CodeStrategy>[
          CodeStrategy.loopSwitch,
          CodeStrategy.nestedIfs,
          CodeStrategy.classSwitch,
          CodeStrategy.stateFunctions,
        ]);
        expect(CodeStrategy.values.length, 4);
        expect(
          CodeStrategy.values.map((e) => e.name).toList(),
          const <String>[
            'loopSwitch',
            'nestedIfs',
            'classSwitch',
            'stateFunctions',
          ],
        );
      },
    );

    test(
      'TableLayout defines auto, equivalenceStride, rowDisplacement and matches TableCompression typedef',
      () {
        expect(TableLayout.values, const <TableLayout>[
          TableLayout.auto,
          TableLayout.equivalenceStride,
          TableLayout.rowDisplacement,
        ]);
        expect(TableLayout.values.length, 3);
        expect(identical(TableCompression.auto, TableLayout.auto), isTrue);
        expect(
          identical(
            TableCompression.equivalenceStride,
            TableLayout.equivalenceStride,
          ),
          isTrue,
        );
        expect(
          identical(
            TableCompression.rowDisplacement,
            TableLayout.rowDisplacement,
          ),
          isTrue,
        );
        expect(identical(TableCompression.values, TableLayout.values), isTrue);
        expect(
          _asTableCompression(TableLayout.auto),
          TableCompression.auto,
        );
        expect(
          _asTableLayout(TableCompression.rowDisplacement),
          TableLayout.rowDisplacement,
        );
      },
    );

    test('MatchPolicy defines longestMatch and leftmostFirst', () {
      expect(MatchPolicy.values, const <MatchPolicy>[
        MatchPolicy.longestMatch,
        MatchPolicy.leftmostFirst,
      ]);
      expect(MatchPolicy.values.length, 2);
      expect(
        MatchPolicy.values.map((e) => e.name).toList(),
        const <String>['longestMatch', 'leftmostFirst'],
      );
    });

    test('const ScannerConfig() exposes exact documented default values', () {
      const config = ScannerConfig();
      expect(config.mode, ScannerMode.code);
      expect(config.unicode, isTrue);
      expect(config.codeStrategy, CodeStrategy.loopSwitch);
      expect(config.tableLayout, TableLayout.auto);
      expect(config.maxRepeat, 1000);
      expect(config.maxTnfaStates, isNull);
      expect(config.maxTdfaStates, isNull);
    });

    test('ScanRule and ScanRule.string expose exact fields and defaults', () {
      const regexDefault = ScanRule(r'[0-9]+');
      expect(regexDefault.pattern, r'[0-9]+');
      expect(regexDefault.isLiteral, isFalse);
      expect(regexDefault.caseSensitive, isTrue);
      expect(regexDefault.multiLine, isFalse);
      expect(regexDefault.dotAll, isFalse);

      const regexCustom = ScanRule(
        r'^a.$',
        caseSensitive: false,
        multiLine: true,
        dotAll: true,
      );
      expect(regexCustom.pattern, r'^a.$');
      expect(regexCustom.isLiteral, isFalse);
      expect(regexCustom.caseSensitive, isFalse);
      expect(regexCustom.multiLine, isTrue);
      expect(regexCustom.dotAll, isTrue);

      const literalDefault = ScanRule.string('return');
      expect(literalDefault.pattern, 'return');
      expect(literalDefault.isLiteral, isTrue);
      expect(literalDefault.caseSensitive, isTrue);
      expect(literalDefault.multiLine, isFalse);
      expect(literalDefault.dotAll, isFalse);

      const literalInsensitive = ScanRule.string(
        'SELECT',
        caseSensitive: false,
      );
      expect(literalInsensitive.pattern, 'SELECT');
      expect(literalInsensitive.isLiteral, isTrue);
      expect(literalInsensitive.caseSensitive, isFalse);
      expect(literalInsensitive.multiLine, isFalse);
      expect(literalInsensitive.dotAll, isFalse);
    });
  });

  // =========================================================================
  // Feature #3: Scanner<T> & Scanner<void> Runtime (Tier 1) — 6 tests
  // =========================================================================
  group('Feature #3: Scanner<T> & Scanner<void> Runtime (Tier 1)', () {
    test(
      'concrete Scanner<String> pull-scans tokens advancing position until null at EOF',
      () {
        final scanner = _PullWordScanner('alpha beta gamma');
        expect(scanner.position, 0);

        expect(scanner.scan(), 'alpha');
        expect(scanner.position, 5);

        expect(scanner.scan(), 'beta');
        expect(scanner.position, 10);

        expect(scanner.scan(), 'gamma');
        expect(scanner.position, 16);

        expect(scanner.scan(), isNull);
        expect(scanner.position, 16);
      },
    );

    test(
      'matchStart, matchEnd, and match expose accurate lazy FileSpan with sourceUrl propagation',
      () {
        final uri = Uri.parse('package:example/foo.txt');
        final scanner = _PullWordScanner('foo\nbar baz', sourceUrl: uri);
        expect(scanner.file.url, uri);

        expect(scanner.scan(), 'foo');
        expect(scanner.matchStart, 0);
        expect(scanner.matchEnd, 3);
        expect(scanner.match.start.offset, 0);
        expect(scanner.match.end.offset, 3);
        expect(scanner.match.length, 3);
        expect(scanner.match.text, 'foo');
        expect(scanner.match.sourceUrl, uri);

        expect(scanner.scan(), 'bar');
        expect(scanner.matchStart, 4);
        expect(scanner.matchEnd, 7);
        expect(scanner.match.start.offset, 4);
        expect(scanner.match.end.offset, 7);
        expect(scanner.match.length, 3);
        expect(scanner.match.text, 'bar');
        expect(scanner.match.sourceUrl, uri);

        expect(scanner.scan(), 'baz');
        expect(scanner.matchStart, 8);
        expect(scanner.matchEnd, 11);
        expect(scanner.match.text, 'baz');
        expect(scanner.match.sourceUrl, uri);

        final noUrlScanner = _PullWordScanner('foo');
        expect(noUrlScanner.file.url, isNull);
        expect(noUrlScanner.scan(), 'foo');
        expect(noUrlScanner.match.sourceUrl, isNull);
        expect(noUrlScanner.match.text, 'foo');
      },
    );

    test(
      'void trivia skipping and nullable T? skipping continue scan() loop until real token or EOF',
      () {
        final scanner = _SkipTriviaAndNullScanner(
          '  _skip1  hello \t _skip2\n world  ',
        );
        final tokens = <String>[];
        while (true) {
          final tok = scanner.scan();
          if (tok == null) {
            break;
          }
          tokens.add(tok);
        }
        expect(tokens, const <String>['hello', 'world']);
        expect(scanner.position, scanner.source.length);
      },
    );

    test(
      'Scanner<void> push/sink scanner processes input to EOF in a single scan() call',
      () {
        final scanner = _SinkWordScanner('a1 b2 c3');
        scanner.scan();
        expect(scanner.position, scanner.source.length);
        expect(scanner.events, const <(String, int, int)>[
          ('a1', 0, 2),
          ('b2', 3, 5),
          ('c3', 6, 8),
        ]);
      },
    );

    test(
      'default onUnmatched throws SourceSpanFormatException("Unexpected character", span)',
      () {
        final uri = Uri.parse('package:example/err.txt');
        final scanner = _StrictLetterScanner('ab@cd', sourceUrl: uri);
        expect(scanner.scan(), 'a');
        expect(scanner.scan(), 'b');

        expectSourceSpanFormatException(
          scanner.scan,
          expectedOffset: 2,
          expectedLength: 1,
          messageContains: 'Unexpected character',
        );

        // Verify exact message, text, and sourceUrl preservation.
        final scanner2 = _StrictLetterScanner('ab@cd', sourceUrl: uri);
        expect(scanner2.scan(), 'a');
        expect(scanner2.scan(), 'b');
        try {
          scanner2.scan();
          fail('Expected SourceSpanFormatException');
        } on SourceSpanFormatException catch (e) {
          expect(e.message, 'Unexpected character');
          expect(e.span, isNotNull);
          expect(e.span!.start.offset, 2);
          expect(e.span!.end.offset, 3);
          expect(e.span!.text, '@');
          expect(e.span!.sourceUrl, uri);
        }
      },
    );

    test(
      'protected parseIntCapture parses valid decimal, signed, and 0x/0X hex integers',
      () {
        final scanner = _IntCaptureScanner(
          '0 42 -42 +42 0x1F 0Xff -0x10 +0x10',
        );
        expect(scanner.parseSlice('0', 0, 1), 0);
        expect(scanner.parseSlice('42', 2, 4), 42);
        expect(scanner.parseSlice('-42', 5, 8), -42);
        expect(scanner.parseSlice('+42', 9, 12), 42);
        expect(scanner.parseSlice('0x1F', 13, 17), 31);
        expect(scanner.parseSlice('0Xff', 18, 22), 255);
        expect(scanner.parseSlice('-0x10', 23, 28), -16);
        expect(scanner.parseSlice('+0x10', 29, 34), 16);
      },
    );
  });

  // =========================================================================
  // Feature #4: Lazy SourceSpan (createLazySourceFile) (Tier 1) — 8 tests
  // =========================================================================
  group('Feature #4: Lazy SourceSpan (createLazySourceFile) (Tier 1)', () {
    test('SourceFile core properties: length, codeUnits, getText, and url', () {
      final cases = <(String, Uri?)>[
        ('hello world\nsecond line', null),
        ('alpha\r\nbeta\ngamma', Uri.parse('package:demo/sample.dart')),
        ('single', Uri.file('/tmp/test.dart')),
      ];

      for (final (src, url) in cases) {
        final lazy = createLazySourceFile(src, url: url);
        final eager = SourceFile.fromString(src, url: url);

        expect(lazy.url, url);
        expect(lazy.url, eager.url);
        expect(lazy.length, src.length);
        expect(lazy.length, eager.length);
        expect(lazy.codeUnits, src.codeUnits);
        expect(lazy.codeUnits, eager.codeUnits);
        expect(lazy.codeUnits.length, src.length);
        for (var i = 0; i < src.length; i++) {
          expect(lazy.codeUnits[i], src.codeUnitAt(i));
        }

        expect(lazy.getText(0), src);
        expect(lazy.getText(3), eager.getText(3));
        expect(lazy.getText(0, 5), eager.getText(0, 5));
        expect(lazy.getText(5, 5), '');
        expect(lazy.getText(src.length), '');
        expect(lazy.getText(src.length, src.length), '');
      }
    });

    test(
      'span(start, [end]) and location(offset) properties and pointSpan()',
      () {
        const src = 'first line\nsecond line\nthird';
        final urls = <Uri?>[Uri.parse('file:///calc.dart'), null];

        for (final url in urls) {
          final lazy = createLazySourceFile(src, url: url);
          final eager = SourceFile.fromString(src, url: url);

          final s = lazy.span(6, 10);
          final es = eager.span(6, 10);
          expect(s, isA<FileSpan>());
          expect(identical(s.file, lazy), isTrue);
          expect(s.sourceUrl, url);
          expect(s.start, isA<FileLocation>());
          expect(s.end, isA<FileLocation>());
          expect(identical(s.start.file, lazy), isTrue);
          expect(identical(s.end.file, lazy), isTrue);
          expect(s.start.sourceUrl, url);
          expect(s.end.sourceUrl, url);
          expect(s.start.offset, 6);
          expect(s.end.offset, 10);
          expect(s.length, 4);
          expect(s.text, 'line');
          expect(s.start.offset, es.start.offset);
          expect(s.end.offset, es.end.offset);
          expect(s.text, es.text);

          final tail = lazy.span(11);
          expect(tail.start.offset, 11);
          expect(tail.end.offset, 28);
          expect(tail.length, 17);
          expect(tail.text, 'second line\nthird');

          final whole = lazy.span(0);
          expect(whole.start.offset, 0);
          expect(whole.end.offset, 28);
          expect(whole.text, src);

          final loc = lazy.location(11);
          expect(loc, isA<FileLocation>());
          expect(identical(loc.file, lazy), isTrue);
          expect(loc.offset, 11);
          expect(loc.sourceUrl, url);

          final ps = loc.pointSpan();
          expect(ps, isA<FileSpan>());
          expect(identical(ps.file, lazy), isTrue);
          expect(ps.start.offset, 11);
          expect(ps.end.offset, 11);
          expect(ps.length, 0);
          expect(ps.text, '');
          expect(ps.sourceUrl, url);
          expect(ps, lazy.span(11, 11));
        }
      },
    );

    test('span composition: expand, union, and subspan', () {
      const src = '0123456789abcdef';
      final url = Uri.parse('comp.dart');
      final lazy = createLazySourceFile(src, url: url);
      final eager = SourceFile.fromString(src, url: url);

      void checkSpan(FileSpan actual, FileSpan expected) {
        expect(actual, isA<FileSpan>());
        expect(identical(actual.file, lazy), isTrue);
        expect(actual.start.offset, expected.start.offset);
        expect(actual.end.offset, expected.end.offset);
        expect(actual.text, expected.text);
      }

      // expand
      checkSpan(
        lazy.span(0, 3).expand(lazy.span(3, 6)),
        eager.span(0, 3).expand(eager.span(3, 6)),
      );
      checkSpan(
        lazy.span(2, 7).expand(lazy.span(5, 10)),
        eager.span(2, 7).expand(eager.span(5, 10)),
      );
      checkSpan(
        lazy.span(2, 10).expand(lazy.span(4, 6)),
        eager.span(2, 10).expand(eager.span(4, 6)),
      );
      checkSpan(
        lazy.span(1, 3).expand(lazy.span(8, 12)),
        eager.span(1, 3).expand(eager.span(8, 12)),
      );
      checkSpan(
        lazy.span(8, 12).expand(lazy.span(1, 3)),
        eager.span(8, 12).expand(eager.span(1, 3)),
      );

      // union
      final u1 = lazy.span(0, 4).union(lazy.span(4, 9));
      expect(u1, isA<FileSpan>());
      expect(u1.start.offset, 0);
      expect(u1.end.offset, 9);
      expect(u1.text, '012345678');

      final u2 = lazy.span(4, 9).union(lazy.span(0, 4));
      expect(u2, isA<FileSpan>());
      expect(u2.start.offset, 0);
      expect(u2.end.offset, 9);

      final u3 = lazy.span(2, 8).union(lazy.span(5, 11));
      expect(u3, isA<FileSpan>());
      expect(u3.start.offset, 2);
      expect(u3.end.offset, 11);

      final u4 = lazy.span(2, 11).union(lazy.span(4, 7));
      expect(u4.start.offset, 2);
      expect(u4.end.offset, 11);

      final u5 = lazy.span(4, 4).union(lazy.span(4, 8));
      expect(u5.start.offset, 4);
      expect(u5.end.offset, 8);

      final nonFileSpan = SourceSpan(
        lazy.location(4),
        lazy.location(8),
        '4567',
      );
      final uCross = lazy.span(0, 4).union(nonFileSpan);
      expect(uCross.start.offset, 0);
      expect(uCross.end.offset, 8);
      expect(uCross.text, '01234567');

      // subspan
      final base = lazy.span(2, 12);
      final eBase = eager.span(2, 12);
      checkSpan(base.subspan(1, 5), eBase.subspan(1, 5));
      checkSpan(base.subspan(4), eBase.subspan(4));
      checkSpan(base.subspan(0), eBase.subspan(0));
      checkSpan(base.subspan(0, 10), eBase.subspan(0, 10));
    });

    test(
      'span value semantics: compareTo, ==, hashCode, and eager FileSpan interoperability',
      () {
        const src = 'abcdef\nghijkl';
        final url = Uri.parse('eq.dart');
        final otherUrl = Uri.parse('other.dart');

        final lazy = createLazySourceFile(src, url: url);
        final eager = SourceFile.fromString(src, url: url);
        final lazyOtherUrl = createLazySourceFile(src, url: otherUrl);
        final lazyNullUrl = createLazySourceFile(src);
        final eagerNullUrl = SourceFile.fromString(src);

        final sDirect = lazy.span(2, 5);
        final sSub = lazy.span(0, 6).subspan(2, 5);
        final sUnion = lazy.span(2, 3).union(lazy.span(3, 5));
        final sExpand = lazy.span(2, 3).expand(lazy.span(4, 5));
        final sOtherInstance = createLazySourceFile(src, url: url).span(2, 5);

        final equalSpans = <SourceSpan>[
          sDirect,
          sSub,
          sUnion,
          sExpand,
          sOtherInstance,
        ];
        for (final a in equalSpans) {
          for (final b in equalSpans) {
            expect(a == b, isTrue);
            expect(a.hashCode, b.hashCode);
          }
        }
        expect(
          <SourceSpan>{sDirect, sSub, sExpand, sOtherInstance}.length,
          1,
        );

        expect(sDirect == lazy.span(1, 5), isFalse);
        expect(sDirect == lazy.span(2, 6), isFalse);
        expect(sDirect == lazyOtherUrl.span(2, 5), isFalse);
        expect(sDirect == lazyNullUrl.span(2, 5), isFalse);
        final Object nonSpan = 'cde';
        expect(sDirect == nonSpan, isFalse);

        // Symmetric interoperability with eager SourceFile.fromString
        expect(lazy.span(2, 5) == eager.span(2, 5), isTrue);
        expect(eager.span(2, 5) == lazy.span(2, 5), isTrue);
        expect(lazyNullUrl.span(2, 5) == eagerNullUrl.span(2, 5), isTrue);
        expect(eagerNullUrl.span(2, 5) == lazyNullUrl.span(2, 5), isTrue);
        expect(lazy.span(2, 5) == eagerNullUrl.span(2, 5), isFalse);
        expect(lazy.span(2, 5) == eager.span(2, 6), isFalse);

        // compareTo
        expect(lazy.span(1, 4).compareTo(lazy.span(2, 3)), lessThan(0));
        expect(lazy.span(2, 3).compareTo(lazy.span(1, 4)), greaterThan(0));
        expect(lazy.span(2, 3).compareTo(lazy.span(2, 5)), lessThan(0));
        expect(lazy.span(2, 5).compareTo(lazy.span(2, 3)), greaterThan(0));
        expect(lazy.span(2, 5).compareTo(lazy.span(2, 5)), 0);

        final lazyList = <FileSpan>[
          lazy.span(4, 6),
          lazy.span(1, 5),
          lazy.span(1, 2),
          lazy.span(4, 4),
        ]..sort();
        final eagerList = <FileSpan>[
          eager.span(4, 6),
          eager.span(1, 5),
          eager.span(1, 2),
          eager.span(4, 4),
        ]..sort();
        expect(
          lazyList.map((s) => (s.start.offset, s.end.offset)).toList(),
          eagerList.map((s) => (s.start.offset, s.end.offset)).toList(),
        );
      },
    );

    test(
      'FileLocation semantics: distance, compareTo, ==, hashCode, and toolString',
      () {
        const src = 'abc\ndefg\nhi';
        final url = Uri.parse('lib/a.dart');
        final lazy = createLazySourceFile(src, url: url);
        final eager = SourceFile.fromString(src, url: url);
        final nullLazy = createLazySourceFile(src);
        final nullEager = SourceFile.fromString(src);

        expect(lazy.location(2).distance(lazy.location(7)), 5);
        expect(lazy.location(7).distance(lazy.location(2)), 5);
        expect(lazy.location(4).distance(lazy.location(4)), 0);

        expect(lazy.location(2).compareTo(lazy.location(7)), lessThan(0));
        expect(lazy.location(7).compareTo(lazy.location(2)), greaterThan(0));
        expect(lazy.location(4).compareTo(lazy.location(4)), 0);

        final l5 = lazy.location(5);
        final s5 = lazy.span(5, 8).start;
        final e5 = eager.location(5);
        expect(l5 == s5, isTrue);
        expect(l5.hashCode, s5.hashCode);
        expect(l5 == e5, isTrue);
        expect(e5 == l5, isTrue);
        expect(l5.hashCode, e5.hashCode);
        expect(l5 == lazy.location(6), isFalse);
        expect(l5 == nullLazy.location(5), isFalse);

        expect(lazy.location(0).toolString, 'lib/a.dart:1:1');
        expect(lazy.location(5).toolString, 'lib/a.dart:2:2');
        expect(lazy.location(11).toolString, 'lib/a.dart:3:3');
        expect(lazy.location(0).toolString, eager.location(0).toolString);
        expect(lazy.location(5).toolString, eager.location(5).toolString);
        expect(lazy.location(11).toolString, eager.location(11).toolString);

        expect(nullLazy.location(5).toolString, 'unknown source:2:2');
        expect(
          nullLazy.location(5).toolString,
          nullEager.location(5).toolString,
        );
      },
    );

    test(
      'on-demand line/column queries: lines, getLine, getColumn, getOffset, and pre-created span resolution',
      () {
        const samples = <String>[
          'first\nsecond\n\nfourth',
          'first\r\nsecond\r\n\r\nfourth',
        ];
        for (final src in samples) {
          final lazy = createLazySourceFile(src, url: Uri.parse('lines.txt'));
          final eager = SourceFile.fromString(src, url: Uri.parse('lines.txt'));

          // Create span & location BEFORE any line/column query.
          final preSpan = lazy.span(6, 12);
          final preLoc = lazy.location(6);
          final eagerPreSpan = eager.span(6, 12);
          final eagerPreLoc = eager.location(6);

          _expectLineColumnParity(lazy, eager, src);

          expect(preSpan.start.line, eagerPreSpan.start.line);
          expect(preSpan.start.column, eagerPreSpan.start.column);
          expect(preSpan.end.line, eagerPreSpan.end.line);
          expect(preSpan.end.column, eagerPreSpan.end.column);
          expect(preLoc.line, eagerPreLoc.line);
          expect(preLoc.column, eagerPreLoc.column);
        }
      },
    );

    test(
      'formatting and diagnostics parity: context, highlight, message, and ANSI color options',
      () {
        final url = Uri.parse('src/app.dart');
        final inputs = <(String, Uri?, List<(int, int)>)>[
          (
            'let x = 1;\nlet y = bad;\nlet z = 3;\n',
            url,
            const <(int, int)>[(19, 22), (0, 3), (0, 11), (11, 11), (35, 35)],
          ),
          (
            'let x = 1;\r\nlet y = bad;\r\nlet z = 3;\r\n',
            url,
            const <(int, int)>[(20, 23), (0, 3), (0, 12), (12, 12), (38, 38)],
          ),
          (
            '\tfoo\tbar\nbaz',
            null,
            const <(int, int)>[(5, 8), (0, 4), (9, 12)],
          ),
        ];

        for (final (src, sampleUrl, ranges) in inputs) {
          final lazy = createLazySourceFile(src, url: sampleUrl);
          final eager = SourceFile.fromString(src, url: sampleUrl);

          for (final (start, end) in ranges) {
            final ls = lazy.span(start, end);
            final es = eager.span(start, end);

            expect(ls.context, es.context);
            expect(ls.highlight(), es.highlight());
            expect(ls.highlight(color: false), es.highlight(color: false));

            final colored = ls.highlight(color: true);
            expect(colored, es.highlight(color: true));
            expect(colored, contains('\u001b['));

            final green = ls.highlight(color: '\u001b[32m');
            expect(green, es.highlight(color: '\u001b[32m'));
            expect(green, contains('\u001b[32m'));

            expect(
              ls.message('Undefined identifier'),
              es.message('Undefined identifier'),
            );
            expect(
              ls.message('Undefined identifier', color: true),
              es.message('Undefined identifier', color: true),
            );
          }
        }
      },
    );

    test(
      'multi-line spans, messageMultiple, highlightMultiple, and SourceSpanFormatException integration',
      () {
        const src =
            'fn main() {\n  val a = 1;\n  val b = 2;\n  val c = 3;\n  return a + b;\n}';
        final url = Uri.parse('main.dart');
        final lazy = createLazySourceFile(src, url: url);
        final eager = SourceFile.fromString(src, url: url);

        final lazyMulti = lazy.span(14, 50);
        final eagerMulti = eager.span(14, 50);
        expect(lazyMulti.context, eagerMulti.context);
        expect(lazyMulti.highlight(), eagerMulti.highlight());
        expect(
          lazyMulti.highlight(color: true),
          eagerMulti.highlight(color: true),
        );
        expect(
          lazyMulti.message('Block error'),
          eagerMulti.message('Block error'),
        );

        final lA = lazy.span(18, 19);
        final lB = lazy.span(31, 32);
        final lExpr = lazy.span(60, 65);
        final eA = eager.span(18, 19);
        final eB = eager.span(31, 32);
        final eExpr = eager.span(60, 65);

        final hMulti = lA.highlightMultiple('defined here', <FileSpan, String>{
          lB: 'also defined',
          lExpr: 'used here',
        });
        expect(
          hMulti,
          eA.highlightMultiple('defined here', <FileSpan, String>{
            eB: 'also defined',
            eExpr: 'used here',
          }),
        );
        expect(hMulti, contains('...'));

        expect(
          lA.messageMultiple(
            'Type mismatch',
            'defined here',
            <FileSpan, String>{lB: 'also defined', lExpr: 'used here'},
          ),
          eA.messageMultiple(
            'Type mismatch',
            'defined here',
            <FileSpan, String>{eB: 'also defined', eExpr: 'used here'},
          ),
        );
        expect(
          lA.messageMultiple(
            'Type mismatch',
            'defined here',
            <FileSpan, String>{lB: 'also defined', lExpr: 'used here'},
            color: true,
            primaryColor: '\u001b[31m',
            secondaryColor: '\u001b[34m',
          ),
          eA.messageMultiple(
            'Type mismatch',
            'defined here',
            <FileSpan, String>{eB: 'also defined', eExpr: 'used here'},
            color: true,
            primaryColor: '\u001b[31m',
            secondaryColor: '\u001b[34m',
          ),
        );

        final lazyExc = SourceSpanFormatException('Bad token', lExpr);
        final eagerExc = SourceSpanFormatException('Bad token', eExpr);
        expect(lazyExc.span, lExpr);
        expect(lazyExc.offset, 60);
        expect(lazyExc.toString(), eagerExc.toString());
      },
    );
  });

  // =========================================================================
  // Feature #5: Shared Table Runner (Tier 1) — 7 tests
  // =========================================================================
  group('Feature #5: Shared Table Runner (Tier 1)', () {
    test(
      'equivalenceStride multi-rule longestMatch keyword vs identifier (runTableMatch & runTableMatchAt)',
      () {
        final classifier = _buildClassifier(
          classCount: 5,
          singles: const <int, int>{0x69: 2, 0x66: 3},
          ranges: const <(int, int, int)>[
            (0x61, 0x65, 4),
            (0x67, 0x68, 4),
            (0x6A, 0x7A, 4),
          ],
        );
        final spec = _DfaSpec(
          stateCount: 4,
          classifier: classifier,
          startOfInput: 1,
          afterLineTerminator: 1,
          afterWord: 1,
          afterLeadSurrogate: 1,
          afterNonWord: 1,
          stateAcceptRule: const <int>[0, 0, 2, 1, 2],
          stateEofAcceptRule: const <int>[0, 0, 2, 1, 2],
          arcs: const <(int, int), _Arc>{
            (1, 2): _Arc(to: 2),
            (1, 3): _Arc(to: 4),
            (1, 4): _Arc(to: 4),
            (2, 3): _Arc(to: 3),
            (2, 2): _Arc(to: 4),
            (2, 4): _Arc(to: 4),
            (3, 2): _Arc(to: 4),
            (3, 3): _Arc(to: 4),
            (3, 4): _Arc(to: 4),
            (4, 2): _Arc(to: 4),
            (4, 3): _Arc(to: 4),
            (4, 4): _Arc(to: 4),
          },
        );

        final table = spec.toEquivalenceStride();
        validateScannerTable(table);
        _expect15BitSafeTable(table);
        expect(table.isRowDisplacement, isFalse);
        expect(table.strideShift, 3);

        final regs = createTableRegisters(table);
        expect(regs, isNull);
        final matchOut = createTableMatchOut();
        expect(matchOut.length, 2);

        final cases = <(String, int, int, int, int)>[
          ('if ', 0, 0, 0, 2),
          ('if', 0, 0, 0, 2),
          ('iffy', 0, 1, 0, 4),
          ('i', 0, 1, 0, 1),
          ('x if y', 2, 0, 2, 4),
          ('x iffy', 2, 1, 2, 6),
        ];

        for (final (input, start, expRule, expStart, expEnd) in cases) {
          expect(runTableMatch(table, input, start, regs, matchOut), expRule);
          expect(matchOut[0], expStart);
          expect(matchOut[1], expEnd);

          expect(runTableMatchAt(table, input, start, regs, matchOut), expRule);
          expect(matchOut[0], expStart);
          expect(matchOut[1], expEnd);
        }

        expect(runTableMatch(table, '123', 0, regs, matchOut), -1);
        expect(runTableMatchAt(table, '123', 0, regs, matchOut), -1);
      },
    );

    test(
      'rowDisplacement layout parity with equivalenceStride, non-ASCII BMP/astral classifier, and non-zero defaultState/defaultTag',
      () {
        final classifier = _buildClassifier(
          classCount: 8,
          singles: const <int, int>{
            0x69: 2, // 'i'
            0x66: 3, // 'f'
            0x00E9: 4, // 'é'
            0x4E2D: 4, // '中'
            0xD83D: 5, // lead surrogate of 😀
            0xDE00: 6, // trail surrogate of 😀
            0x5F: 7, // '_'
          },
          ranges: const <(int, int, int)>[
            (0x61, 0x65, 4),
            (0x67, 0x68, 4),
            (0x6A, 0x7A, 4),
          ],
        );

        final spec = _DfaSpec(
          stateCount: 6,
          classifier: classifier,
          startOfInput: 1,
          afterLineTerminator: 1,
          afterWord: 1,
          afterLeadSurrogate: 1,
          afterNonWord: 1,
          registerCount: 3,
          stateAcceptRule: const <int>[0, 0, 2, 1, 2, 0, 3],
          stateAcceptTag: const <int>[0, 0, 3, 3, 3, 0, 3],
          stateEofAcceptRule: const <int>[0, 0, 2, 1, 2, 0, 3],
          stateEofAcceptTag: const <int>[0, 0, 3, 3, 3, 0, 3],
          tagCmds: const <List<(int, int, int)>>[
            <(int, int, int)>[],
            <(int, int, int)>[(_opSetPos, 0, 0), (_opSetPos, 1, 0)],
            <(int, int, int)>[(_opSetPos, 1, 0)],
            <(int, int, int)>[(_opSetPos, 2, 0)],
          ],
          arcs: const <(int, int), _Arc>{
            (1, 2): _Arc(to: 2, tag: 1),
            (1, 3): _Arc(to: 4, tag: 1),
            (1, 4): _Arc(to: 4, tag: 1),
            (1, 7): _Arc(to: 4, tag: 1),
            (1, 5): _Arc(to: 5, tag: 1),
            (2, 3): _Arc(to: 3, tag: 2),
            (2, 2): _Arc(to: 4, tag: 2),
            (2, 4): _Arc(to: 4, tag: 2),
            (2, 7): _Arc(to: 4, tag: 2),
            (3, 2): _Arc(to: 4, tag: 2),
            (3, 3): _Arc(to: 4, tag: 2),
            (3, 4): _Arc(to: 4, tag: 2),
            (3, 7): _Arc(to: 4, tag: 2),
            (4, 2): _Arc(to: 4, tag: 2),
            (4, 3): _Arc(to: 4, tag: 2),
            (4, 4): _Arc(to: 4, tag: 2),
            (4, 7): _Arc(to: 4, tag: 2),
            (5, 6): _Arc(to: 6, tag: 2),
          },
        );

        final strideTable = spec.toEquivalenceStride();
        final rowTable = spec.toRowDisplacement();
        validateScannerTable(strideTable);
        validateScannerTable(rowTable);
        _expect15BitSafeTable(strideTable);
        _expect15BitSafeTable(rowTable);

        expect(rowTable.isRowDisplacement, isTrue);
        expect(rowTable.defaultState[4], 4);
        expect(rowTable.defaultTag![4], 2);
        var maxBase = 0;
        for (var i = 0; i < rowTable.base.length; i++) {
          final b = rowTable.base[i];
          if (b > maxBase) {
            maxBase = b;
          }
        }
        expect(rowTable.check.length, greaterThanOrEqualTo(maxBase + 8));
        expect(rowTable.check, contains(_sentinel));

        final inputs = <(String, int)>[
          ('if ', 0),
          ('if', 0),
          ('ifé中_', 0),
          ('é中!', 0),
          ('😀', 0),
          ('\uD83D!', 0),
          ('999', 0),
          ('  ifé', 2),
        ];

        final regsS = createTableRegisters(strideTable)!;
        final regsR = createTableRegisters(rowTable)!;
        final outS = createTableMatchOut();
        final outR = createTableMatchOut();

        for (final (input, start) in inputs) {
          regsS.fillRange(0, regsS.length, -9);
          regsR.fillRange(0, regsR.length, -9);
          final rS = runTableMatch(strideTable, input, start, regsS, outS);
          final rR = runTableMatch(rowTable, input, start, regsR, outR);
          expect(rR, rS, reason: 'rule mismatch on "$input"@$start');
          if (rS >= 0) {
            expect(outR, outS, reason: 'matchOut mismatch on "$input"@$start');
            expect(regsR, regsS, reason: 'regs mismatch on "$input"@$start');
          }
        }

        // Verify exact expected captures & bounds.
        regsR.fillRange(0, regsR.length, -9);
        expect(runTableMatch(rowTable, 'ifé中_', 0, regsR, outR), 1);
        expect(outR, const <int>[0, 5]);
        expect(regsR, const <int>[0, 4, 5]);

        regsR.fillRange(0, regsR.length, -9);
        expect(runTableMatch(rowTable, '😀', 0, regsR, outR), 2);
        expect(outR, const <int>[0, 2]);
        expect(regsR, const <int>[0, 1, 2]);

        expect(runTableMatch(rowTable, '\uD83D!', 0, regsR, outR), -1);
      },
    );

    test(
      'tag bytecode execution (setPos, setNeg, copy) and register/matchOut allocation helpers',
      () {
        final classifier = _buildClassifier(
          classCount: 6,
          singles: const <int, int>{
            0x61: 2, // 'a'
            0x62: 3, // 'b'
            0x63: 4, // 'c'
            0x64: 5, // 'd'
          },
        );
        final spec = _DfaSpec(
          stateCount: 5,
          classifier: classifier,
          startOfInput: 1,
          afterLineTerminator: 1,
          afterWord: 1,
          afterLeadSurrogate: 1,
          afterNonWord: 1,
          registerCount: 4,
          stateAcceptRule: const <int>[0, 0, 0, 1, 1, 1],
          stateAcceptTag: const <int>[0, 0, 0, 3, 0, 0],
          stateEofAcceptRule: const <int>[0, 0, 0, 1, 1, 1],
          stateEofAcceptTag: const <int>[0, 0, 0, 3, 0, 0],
          tagCmds: const <List<(int, int, int)>>[
            <(int, int, int)>[],
            <(int, int, int)>[(_opSetPos, 0, 0)],
            <(int, int, int)>[(_opSetPos, 1, 0), (_opSetPos, 2, 0)],
            <(int, int, int)>[(_opSetPos, 3, 0)],
            <(int, int, int)>[
              (_opSetPos, 1, 0),
              (_opSetNeg, 2, 0),
              (_opCopy, 3, 2),
            ],
            <(int, int, int)>[
              (_opSetPos, 1, 0),
              (_opCopy, 2, 0),
              (_opCopy, 3, 1),
            ],
          ],
          arcs: const <(int, int), _Arc>{
            (1, 2): _Arc(to: 2, tag: 1),
            (2, 3): _Arc(to: 3, tag: 2),
            (2, 4): _Arc(to: 4, tag: 4),
            (2, 5): _Arc(to: 5, tag: 5),
          },
        );

        for (final table in <ScannerTable>[
          spec.toEquivalenceStride(),
          spec.toRowDisplacement(),
        ]) {
          validateScannerTable(table);
          _expect15BitSafeTable(table);

          final regs = createTableRegisters(table);
          expect(regs, isA<Int32List>());
          expect(regs!.length, 4);
          final out = createTableMatchOut();
          expect(out, isA<Int32List>());
          expect(out.length, 2);

          regs.fillRange(0, 4, 99);
          expect(runTableMatch(table, 'ab', 0, regs, out), 0);
          expect(out, const <int>[0, 2]);
          expect(regs, const <int>[0, 1, 1, 2]);

          regs.fillRange(0, 4, 99);
          expect(runTableMatch(table, 'ac', 0, regs, out), 0);
          expect(out, const <int>[0, 2]);
          expect(regs, const <int>[0, 1, -1, -1]);

          regs.fillRange(0, 4, 99);
          expect(runTableMatch(table, 'ad', 0, regs, out), 0);
          expect(out, const <int>[0, 2]);
          expect(regs, const <int>[0, 1, 0, 1]);

          regs.fillRange(0, 4, 99);
          expect(runTableMatch(table, 'xxxab!', 3, regs, out), 0);
          expect(out, const <int>[3, 5]);
          expect(regs, const <int>[3, 4, 4, 5]);
        }
      },
    );

    test(
      'stateEofAcceptRule and stateEofAcceptTag perform EOF-only acceptance',
      () {
        final classifier = _buildClassifier(
          classCount: 5,
          singles: const <int, int>{0x61: 2, 0x62: 3, 0x63: 4},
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
          stateAcceptRule: const <int>[0, 0, 0, 0, 0],
          stateEofAcceptRule: const <int>[0, 0, 0, 0, 1],
          stateEofAcceptTag: const <int>[0, 0, 0, 0, 2],
          tagCmds: const <List<(int, int, int)>>[
            <(int, int, int)>[],
            <(int, int, int)>[(_opSetPos, 0, 0)],
            <(int, int, int)>[(_opSetPos, 1, 0)],
          ],
          arcs: const <(int, int), _Arc>{
            (1, 2): _Arc(to: 2, tag: 1),
            (2, 3): _Arc(to: 3),
            (3, 4): _Arc(to: 4),
          },
        );

        for (final table in <ScannerTable>[
          spec.toEquivalenceStride(),
          spec.toRowDisplacement(),
        ]) {
          validateScannerTable(table);
          final regs = createTableRegisters(table)!;
          final out = createTableMatchOut();

          expect(runTableMatch(table, 'abc', 0, regs, out), 0);
          expect(out, const <int>[0, 3]);
          expect(regs, const <int>[0, 3]);

          expect(runTableMatch(table, 'xxabc', 2, regs, out), 0);
          expect(out, const <int>[2, 5]);
          expect(regs, const <int>[2, 5]);

          expect(runTableMatch(table, 'abcd', 0, regs, out), -1);
          expect(runTableMatch(table, 'ab', 0, regs, out), -1);
        }
      },
    );

    test(
      'trailing lookahead ruleMatchEndReg restores cursor with 0x7FFF sentinel for non-lookahead rules',
      () {
        final classifier = _buildClassifier(
          classCount: 5,
          singles: const <int, int>{0x61: 2, 0x62: 3, 0x7A: 4},
        );
        final spec = _DfaSpec(
          stateCount: 4,
          classifier: classifier,
          startOfInput: 1,
          afterLineTerminator: 1,
          afterWord: 1,
          afterLeadSurrogate: 1,
          afterNonWord: 1,
          registerCount: 1,
          stateAcceptRule: const <int>[0, 0, 0, 1, 2],
          stateEofAcceptRule: const <int>[0, 0, 0, 1, 2],
          tagCmds: const <List<(int, int, int)>>[
            <(int, int, int)>[],
            <(int, int, int)>[(_opSetPos, 0, 0)],
          ],
          ruleMatchEndReg: Uint16List.fromList(const <int>[0, _sentinel]),
          arcs: const <(int, int), _Arc>{
            (1, 2): _Arc(to: 2),
            (1, 4): _Arc(to: 4),
            (2, 3): _Arc(to: 3, tag: 1),
          },
        );

        for (final table in <ScannerTable>[
          spec.toEquivalenceStride(),
          spec.toRowDisplacement(),
        ]) {
          validateScannerTable(table);
          _expect15BitSafeTable(table);
          final regs = createTableRegisters(table)!;
          final out = createTableMatchOut();

          expect(runTableMatch(table, 'ab', 0, regs, out), 0);
          expect(out, const <int>[0, 1]);
          expect(regs[0], 1);

          expect(runTableMatch(table, 'abc', 0, regs, out), 0);
          expect(out, const <int>[0, 1]);
          expect(regs[0], 1);

          expect(runTableMatch(table, 'xxab', 2, regs, out), 0);
          expect(out, const <int>[2, 3]);
          expect(regs[0], 3);

          expect(runTableMatch(table, 'ac', 0, regs, out), -1);
          expect(runTableMatch(table, 'a', 0, regs, out), -1);

          expect(runTableMatch(table, 'z', 0, regs, out), 1);
          expect(out, const <int>[0, 1]);
        }
      },
    );

    test(
      'context-sensitive 5-way startStates selection including line terminators, CRLF, lead surrogate, and /iu word chars',
      () {
        final classifier = _buildClassifier(
          classCount: 3,
          singles: const <int, int>{0x78: 2, 0x0A: 2},
        );

        List<ScannerTable> buildContextTables({
          required bool unicodeIgnoreCaseWordBoundary,
        }) {
          final spec = _DfaSpec(
            stateCount: 10,
            classifier: classifier,
            startOfInput: 1,
            afterLineTerminator: 2,
            afterWord: 3,
            afterLeadSurrogate: 4,
            afterNonWord: 5,
            unicode: true,
            unicodeIgnoreCaseWordBoundary: unicodeIgnoreCaseWordBoundary,
            stateAcceptRule: const <int>[0, 0, 0, 0, 0, 0, 1, 2, 3, 4, 5],
            stateEofAcceptRule: const <int>[0, 0, 0, 0, 0, 0, 1, 2, 3, 4, 5],
            arcs: const <(int, int), _Arc>{
              (1, 2): _Arc(to: 6),
              (2, 2): _Arc(to: 7),
              (3, 2): _Arc(to: 8),
              (4, 2): _Arc(to: 9),
              (5, 2): _Arc(to: 10),
            },
          );
          final tables = <ScannerTable>[
            spec.toEquivalenceStride(),
            spec.toRowDisplacement(),
          ];
          for (final t in tables) {
            validateScannerTable(t);
            _expect15BitSafeTable(t);
          }
          return tables;
        }

        final out = createTableMatchOut();

        for (final tableA in buildContextTables(
          unicodeIgnoreCaseWordBoundary: false,
        )) {
          final layout = 'isRowDisplacement=${tableA.isRowDisplacement}';

          // startOfInput -> Rule 0
          expect(runTableMatchAt(tableA, 'x', 0, null, out), 0, reason: layout);

          // afterLineTerminator -> Rule 1 (including CRLF: no CRLF exception)
          for (final input in const <String>[
            '\nx',
            '\rx',
            '\r\n',
            '\u2028x',
            '\u2029x',
          ]) {
            expect(
              runTableMatchAt(tableA, input, 1, null, out),
              1,
              reason:
                  'Expected afterLineTerminator on code units '
                  '${input.codeUnits} ($layout)',
            );
          }

          // afterWord -> Rule 2
          for (final input in const <String>['ax', 'Zx', '0x', '_x']) {
            expect(
              runTableMatchAt(tableA, input, 1, null, out),
              2,
              reason: layout,
            );
          }

          // afterLeadSurrogate -> Rule 3
          expect(
            runTableMatchAt(tableA, '\uD83Dx', 1, null, out),
            3,
            reason: layout,
          );

          // afterNonWord -> Rule 4 (including U+017F & U+212A when /iu word boundary is off)
          for (final input in const <String>[
            '!x',
            ' x',
            '\uDE00x',
            '\u017Fx',
            '\u212Ax',
          ]) {
            expect(
              runTableMatchAt(tableA, input, 1, null, out),
              4,
              reason: layout,
            );
          }
        }

        // With unicodeIgnoreCaseWordBoundary: true, U+017F (ſ) and U+212A (K) are word chars.
        for (final tableB in buildContextTables(
          unicodeIgnoreCaseWordBoundary: true,
        )) {
          final layout = 'isRowDisplacement=${tableB.isRowDisplacement}';
          expect(
            runTableMatchAt(tableB, '\u017Fx', 1, null, out),
            2,
            reason: layout,
          );
          expect(
            runTableMatchAt(tableB, '\u212Ax', 1, null, out),
            2,
            reason: layout,
          );
          expect(
            runTableMatchAt(tableB, '!x', 1, null, out),
            4,
            reason: layout,
          );
        }
      },
    );

    test(
      'saveMarker speculative fallback and rewind (a(?:bc)?) in both equivalenceStride and rowDisplacement',
      () {
        final classifier = _buildClassifier(
          classCount: 5,
          singles: const <int, int>{0x61: 2, 0x62: 3, 0x63: 4},
        );
        final spec = _DfaSpec(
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
          stateAcceptRule: const <int>[0, 1, 0, 0, 1],
          stateAcceptTag: const <int>[0, 2, 0, 0, 2],
          stateEofAcceptRule: const <int>[0, 1, 0, 0, 1],
          stateEofAcceptTag: const <int>[0, 2, 0, 0, 2],
          tagCmds: const <List<(int, int, int)>>[
            <(int, int, int)>[],
            <(int, int, int)>[(_opSetPos, 0, 0)],
            <(int, int, int)>[(_opSetPos, 1, 0)],
          ],
          arcs: const <(int, int), _Arc>{
            (2, 2): _Arc(to: 1, tag: 1),
            (1, 3): _Arc(to: 3),
            (3, 4): _Arc(to: 4),
          },
        );

        for (final table in <ScannerTable>[
          spec.toEquivalenceStride(),
          spec.toRowDisplacement(),
        ]) {
          validateScannerTable(table);
          _expect15BitSafeTable(table);
          final regs = createTableRegisters(table)!;
          final out = createTableMatchOut();

          // Dead transition from s3 rewinds to s1 saveMarker.
          regs.fillRange(0, 2, -9);
          expect(runTableMatch(table, 'abx', 0, regs, out), 0);
          expect(out, const <int>[0, 1]);
          expect(regs, const <int>[0, 1]);

          // EOF on non-accepting s3 rewinds to s1 saveMarker.
          regs.fillRange(0, 2, -9);
          expect(runTableMatch(table, 'ab', 0, regs, out), 0);
          expect(out, const <int>[0, 1]);
          expect(regs, const <int>[0, 1]);

          // Full match reaches s4.
          regs.fillRange(0, 2, -9);
          expect(runTableMatch(table, 'abc', 0, regs, out), 0);
          expect(out, const <int>[0, 3]);
          expect(regs, const <int>[0, 3]);

          // Immediate EOF on s1 saveMarker.
          regs.fillRange(0, 2, -9);
          expect(runTableMatch(table, 'a', 0, regs, out), 0);
          expect(out, const <int>[0, 1]);
          expect(regs, const <int>[0, 1]);
        }
      },
    );
  });
}
