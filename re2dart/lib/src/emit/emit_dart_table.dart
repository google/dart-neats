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

import 'dart:math' as math;
import 'dart:typed_data';

import '../annotations.dart';
import '../dfa/charset.dart';
import '../dfa/ir.dart';
import '../runtime/table_runner.dart';

/// Auto-layout cell threshold: `(stateCount + 1) * stride <= 16384` selects
/// [TableLayout.equivalenceStride]; larger DFAs use
/// [TableLayout.rowDisplacement].
const int _autoEquivalenceStrideCellLimit = 16384;

/// Compiles [ir] into a validated 16-bit [ScannerTable].
///
/// Every [Uint16List] table cell is in `0x0000..0xFFFF`. Throws
/// [ScannerCompileException] if the automaton or forced [layout] exceeds the
/// 16-bit limit.
ScannerTable buildScannerTable(
  ScannerIr ir, {
  TableLayout layout = TableLayout.auto,
}) {
  ir.validate();

  final classCount = ir.alphabet.classCount;
  _check16Bit(classCount - 1, 'alphabet max equivalence class');

  final stateCount = ir.states.length;
  _check16Bit(stateCount, 'DFA state count');

  final ruleCount = ir.rules.length;
  _check16Bit(ruleCount, 'scanner rule count');

  final registerCount = ir.registerCount;
  if (registerCount >= ScannerTable.sentinel) {
    throw ScannerCompileException(
      'Scanner registerCount ($registerCount) exceeds 16-bit table limit '
      '(${ScannerTable.sentinel - 1}).',
    );
  }

  // 1. Two-stage BMP character classifier (`asciiEc`, `bmpHigh`, `bmpLow`).
  final ecOfUnit = Uint16List(65536);
  for (final r in ir.alphabet.ranges) {
    ecOfUnit.fillRange(r.start, r.end, r.classId);
  }
  final asciiEc = ecOfUnit.sublist(0, 128);
  final blockIndexByKey = <String, int>{};
  final bmpHigh = Uint16List(1024);
  final bmpLowCodes = <int>[];
  for (var block = 0; block < 1024; block++) {
    final start = block * 64;
    final slice = ecOfUnit.sublist(start, start + 64);
    final key = String.fromCharCodes(slice);
    final idx = blockIndexByKey.putIfAbsent(key, () {
      final nextIdx = blockIndexByKey.length;
      bmpLowCodes.addAll(slice);
      return nextIdx;
    });
    bmpHigh[block] = idx;
  }
  final bmpLow = Uint16List.fromList(bmpLowCodes);

  // 2. State renumbering: `0` = dead, `1..maxSpecialIndex` = `saveMarker`,
  //    `maxSpecialIndex + 1..stateCount` = normal states.
  final irToTable = Int32List(stateCount);
  final tableToIr = Int32List(stateCount + 1)..[0] = -1;
  var nextTableIdx = 1;
  for (final s in ir.states) {
    if (s.saveMarker) {
      irToTable[s.id] = nextTableIdx;
      tableToIr[nextTableIdx] = s.id;
      nextTableIdx++;
    }
  }
  final maxSpecialIndex = nextTableIdx - 1;
  for (final s in ir.states) {
    if (!s.saveMarker) {
      irToTable[s.id] = nextTableIdx;
      tableToIr[nextTableIdx] = s.id;
      nextTableIdx++;
    }
  }

  // 3. Compact referenced non-empty tag commands into 16-bit bytecode.
  final cmdRemap = Int32List(ir.tagCommands.length);
  final usedOrigCmds = <int>[];
  void markCmd(int origCmdId) {
    if (origCmdId == 0 || ir.tagCommands[origCmdId].isEmpty) {
      return;
    }
    if (cmdRemap[origCmdId] == 0) {
      cmdRemap[origCmdId] = -1;
      usedOrigCmds.add(origCmdId);
    }
  }

  for (final s in ir.states) {
    markCmd(s.finalTagCmd);
    markCmd(s.eofTagCmd);
    for (final tr in s.transitions) {
      markCmd(tr.tagCmd);
      markCmd(tr.lookaheadTagCmd);
    }
  }
  usedOrigCmds.sort();

  Uint16List? tagCmdOffsets;
  Uint16List? tagCmdOps;
  if (usedOrigCmds.isNotEmpty) {
    _check16Bit(usedOrigCmds.length, 'tag command count');
    final offsets = <int>[0, 0];
    final ops = <int>[];
    var opCount = 0;
    for (var i = 0; i < usedOrigCmds.length; i++) {
      final origId = usedOrigCmds[i];
      cmdRemap[origId] = i + 1;
      for (final op in ir.tagCommands[origId]) {
        final opKind = switch (op.op) {
          IrTagOpKind.setPos => ScannerTable.opSetPos,
          IrTagOpKind.setNeg => ScannerTable.opSetNeg,
          IrTagOpKind.copy => ScannerTable.opCopy,
        };
        ops
          ..add(opKind)
          ..add(op.dst)
          ..add(op.src ?? 0);
        opCount++;
      }
      _check16Bit(opCount, 'tag bytecode operation count');
      offsets.add(opCount);
    }
    tagCmdOffsets = Uint16List.fromList(offsets);
    tagCmdOps = Uint16List.fromList(ops);
  }

  int remapTag(int origCmdId) =>
      (origCmdId == 0 || usedOrigCmds.isEmpty) ? 0 : cmdRemap[origCmdId];

  // 4. Per-state acceptance and trailing-lookahead rule tables.
  final stateAcceptRule = Uint16List(stateCount + 1);
  final acceptTagCodes = Uint16List(stateCount + 1);
  final stateEofAcceptRule = Uint16List(stateCount + 1);
  final eofTagCodes = Uint16List(stateCount + 1);
  var hasStateAcceptTag = false;
  var hasStateEofTag = false;

  for (var tIdx = 1; tIdx <= stateCount; tIdx++) {
    final s = ir.states[tableToIr[tIdx]];
    if (s.acceptRule != null) {
      stateAcceptRule[tIdx] = s.acceptRule! + 1;
    }
    final accTag = remapTag(s.finalTagCmd);
    if (accTag != 0) {
      acceptTagCodes[tIdx] = accTag;
      hasStateAcceptTag = true;
    }
    if (s.eofAcceptRule != null) {
      stateEofAcceptRule[tIdx] = s.eofAcceptRule! + 1;
    }
    final eofTag = remapTag(s.eofTagCmd);
    if (eofTag != 0) {
      eofTagCodes[tIdx] = eofTag;
      hasStateEofTag = true;
    }
  }

  final stateAcceptTag = hasStateAcceptTag ? acceptTagCodes : null;
  final stateEofAcceptTag = hasStateEofTag ? eofTagCodes : null;

  final hasMatchEndReg = ir.rules.any((r) => r.matchEndReg != null);
  final ruleMatchEndReg = hasMatchEndReg
      ? Uint16List.fromList(<int>[
          for (final r in ir.rules) r.matchEndReg ?? ScannerTable.sentinel,
        ])
      : null;

  // 5. Layout selection (`equivalenceStride`, `rowDisplacement`, `auto`).
  final strideShift = classCount <= 2 ? 1 : (classCount - 1).bitLength;
  final stride = 1 << strideShift;
  final eqFits16Bit =
      strideShift <= 15 &&
      (stateCount << strideShift) <= ScannerTable.maxTableValue;
  final eqCellCount = (stateCount + 1) * stride;

  final useRowDisplacement = switch (layout) {
    TableLayout.auto =>
      !eqFits16Bit || eqCellCount > _autoEquivalenceStrideCellLimit,
    TableLayout.equivalenceStride => false,
    TableLayout.rowDisplacement => true,
  };

  final isLongestMatch = ir.matchPolicy == MatchPolicy.longestMatch;
  final starts = ir.startStates;

  final ScannerTable table;
  if (!useRowDisplacement) {
    if (!eqFits16Bit) {
      throw ScannerCompileException(
        'Scanner cannot fit in TableLayout.equivalenceStride: '
        'stateCount ($stateCount) << strideShift ($strideShift) = '
        '${stateCount << strideShift} exceeds 16-bit table limit '
        '(${ScannerTable.maxTableValue}). '
        'Use TableLayout.rowDisplacement or TableLayout.auto.',
      );
    }

    int shiftState(int irStateId) => irToTable[irStateId] << strideShift;

    final trans = Uint16List(eqCellCount);
    final transTagCodes = Uint16List(eqCellCount);
    final transLaRuleCodes = Uint16List(eqCellCount);
    final transLaTagCodes = Uint16List(eqCellCount);
    var hasTransTag = false;
    var hasTransLaRule = false;
    var hasTransLaTag = false;

    for (var tIdx = 1; tIdx <= stateCount; tIdx++) {
      final rowOffset = tIdx << strideShift;
      final s = ir.states[tableToIr[tIdx]];
      for (final tr in s.transitions) {
        final slot = rowOffset | tr.classId;
        if (tr.to != null) {
          trans[slot] = shiftState(tr.to!);
        }
        final tag = remapTag(tr.tagCmd);
        if (tag != 0) {
          transTagCodes[slot] = tag;
          hasTransTag = true;
        }
        if (tr.lookaheadAcceptRule != null) {
          transLaRuleCodes[slot] = tr.lookaheadAcceptRule! + 1;
          hasTransLaRule = true;
        }
        final laTag = remapTag(tr.lookaheadTagCmd);
        if (laTag != 0) {
          transLaTagCodes[slot] = laTag;
          hasTransLaTag = true;
        }
      }
    }

    table = ScannerTable.equivalenceStride(
      asciiEc: asciiEc,
      bmpHigh: bmpHigh,
      bmpLow: bmpLow,
      classCount: classCount,
      strideShift: strideShift,
      startOfInput: shiftState(starts.startOfInput),
      afterLineTerminator: shiftState(starts.afterLineTerminator),
      afterWord: shiftState(starts.afterWord),
      afterUnicodeIgnoreCaseWord: shiftState(starts.afterUnicodeIgnoreCaseWord),
      afterLeadSurrogate: shiftState(starts.afterLeadSurrogate),
      afterNonWord: shiftState(starts.afterNonWord),
      unicode: ir.unicode,
      unicodeIgnoreCaseWordBoundary: ir.unicodeIgnoreCaseWordBoundary,
      needsMarker: ir.needsMarker,
      isLongestMatch: isLongestMatch,
      registerCount: registerCount,
      maxSpecial: maxSpecialIndex << strideShift,
      stateAcceptRule: stateAcceptRule,
      stateAcceptTag: stateAcceptTag,
      stateEofAcceptRule: stateEofAcceptRule,
      stateEofAcceptTag: stateEofAcceptTag,
      trans: trans,
      transTag: hasTransTag ? transTagCodes : null,
      transLookaheadRule: hasTransLaRule ? transLaRuleCodes : null,
      transLookaheadTag: hasTransLaTag ? transLaTagCodes : null,
      tagCmdOffsets: tagCmdOffsets,
      tagCmdOps: tagCmdOps,
      ruleMatchEndReg: ruleMatchEndReg,
    );
  } else {
    if (stateCount >= ScannerTable.sentinel) {
      throw ScannerCompileException(
        'Scanner stateCount ($stateCount) exceeds TableLayout.rowDisplacement '
        '16-bit limit (${ScannerTable.sentinel - 1}).',
      );
    }

    final defaultState = Uint16List(stateCount + 1);
    final defaultTagCodes = Uint16List(stateCount + 1);
    var hasDefaultTag = false;
    var hasNextTag = false;
    var hasNextLaRule = false;
    var hasNextLaTag = false;

    final nonDefaultRows = List<List<_RowDispEntry>>.generate(
      stateCount + 1,
      (_) => <_RowDispEntry>[],
      growable: false,
    );

    for (var tIdx = 1; tIdx <= stateCount; tIdx++) {
      final s = ir.states[tableToIr[tIdx]];
      final freq = <(int, int), int>{};
      final rowTargets = Int32List(classCount);
      final rowTags = Int32List(classCount);
      final rowLaRules = Int32List(classCount);
      final rowLaTags = Int32List(classCount);

      for (final tr in s.transitions) {
        final ec = tr.classId;
        rowTargets[ec] = tr.to == null ? 0 : irToTable[tr.to!];
        rowTags[ec] = remapTag(tr.tagCmd);
        rowLaRules[ec] = tr.lookaheadAcceptRule == null
            ? 0
            : tr.lookaheadAcceptRule! + 1;
        rowLaTags[ec] = remapTag(tr.lookaheadTagCmd);
      }

      // Compute joint `(target, tag)` default strictly over arcs with
      // `lookaheadAcceptRule == null` (`rowLaRules[ec] == 0`) so lookahead arcs
      // ALWAYS remain explicit owned entries in `check[]`/`next*[]`.
      for (var ec = 1; ec < classCount; ec++) {
        if (rowLaRules[ec] == 0) {
          final pair = (rowTargets[ec], rowTags[ec]);
          freq[pair] = (freq[pair] ?? 0) + 1;
        }
      }

      var bestPair = (0, 0);
      var bestCount = -1;
      for (final entry in freq.entries) {
        final pair = entry.key;
        final count = entry.value;
        if (count > bestCount ||
            (count == bestCount && _preferDefaultPair(pair, bestPair))) {
          bestPair = pair;
          bestCount = count;
        }
      }

      defaultState[tIdx] = bestPair.$1;
      if (bestPair.$2 != 0) {
        defaultTagCodes[tIdx] = bestPair.$2;
        hasDefaultTag = true;
      }

      final nonDefaults = nonDefaultRows[tIdx];
      for (var ec = 1; ec < classCount; ec++) {
        final target = rowTargets[ec];
        final tag = rowTags[ec];
        final laRule = rowLaRules[ec];
        final laTag = rowLaTags[ec];
        if (laRule != 0 || target != bestPair.$1 || tag != bestPair.$2) {
          nonDefaults.add(
            _RowDispEntry(
              ec: ec,
              target: target,
              tag: tag,
              laRule: laRule,
              laTag: laTag,
            ),
          );
          if (tag != 0) hasNextTag = true;
          if (laRule != 0) hasNextLaRule = true;
          if (laTag != 0) hasNextLaTag = true;
        }
      }
    }

    // Tarjan-Yao First-Fit Decreasing (FFD) row packing.
    final sortedStates = <int>[for (var s = 1; s <= stateCount; s++) s]
      ..sort((a, b) {
        final cmp = nonDefaultRows[b].length.compareTo(
          nonDefaultRows[a].length,
        );
        return cmp != 0 ? cmp : a.compareTo(b);
      });

    final base = Uint16List(stateCount + 1);
    final checkCodes = <int>[];
    final nextStateCodes = <int>[];
    final nextTagCodes = <int>[];
    final nextLaRuleCodes = <int>[];
    final nextLaTagCodes = <int>[];

    void ensureCapacity(int minLen) {
      while (checkCodes.length < minLen) {
        checkCodes.add(ScannerTable.sentinel);
        nextStateCodes.add(0);
        nextTagCodes.add(0);
        nextLaRuleCodes.add(0);
        nextLaTagCodes.add(0);
      }
    }

    var firstFreeSlot = 0;
    var maxBase = 0;
    final minNextBaseByFootprint = <String, int>{};

    for (final tIdx in sortedStates) {
      final entries = nonDefaultRows[tIdx];
      if (entries.isEmpty) {
        base[tIdx] = 0;
        continue;
      }
      final minEc = entries.first.ec;
      final maxEc = entries.last.ec;
      final footprintKey = String.fromCharCodes(<int>[
        for (var i = 0; i < entries.length; i++) entries[i].ec,
      ]);
      final minFromFree = firstFreeSlot > minEc ? firstFreeSlot - minEc : 0;
      final minFromPrev = minNextBaseByFootprint[footprintKey] ?? 0;
      var b = minFromFree > minFromPrev ? minFromFree : minFromPrev;
      searchBase:
      while (true) {
        while (b <= ScannerTable.maxTableValue &&
            b + minEc < checkCodes.length &&
            checkCodes[b + minEc] != ScannerTable.sentinel) {
          b++;
        }
        if (b > ScannerTable.maxTableValue) {
          throw ScannerCompileException(
            'Row-displacement base offset ($b) for state $tIdx exceeds '
            '16-bit table limit (${ScannerTable.maxTableValue}).',
          );
        }
        for (var i = 1; i < entries.length; i++) {
          final slot = b + entries[i].ec;
          if (slot < checkCodes.length &&
              checkCodes[slot] != ScannerTable.sentinel) {
            b++;
            continue searchBase;
          }
        }
        break;
      }

      minNextBaseByFootprint[footprintKey] = b + 1;
      base[tIdx] = b;
      if (b > maxBase) {
        maxBase = b;
      }
      ensureCapacity(b + maxEc + 1);
      for (var i = 0; i < entries.length; i++) {
        final e = entries[i];
        final slot = b + e.ec;
        checkCodes[slot] = tIdx;
        nextStateCodes[slot] = e.target;
        nextTagCodes[slot] = e.tag;
        nextLaRuleCodes[slot] = e.laRule;
        nextLaTagCodes[slot] = e.laTag;
      }
      while (firstFreeSlot < checkCodes.length &&
          checkCodes[firstFreeSlot] != ScannerTable.sentinel) {
        firstFreeSlot++;
      }
    }

    // Pad trailing `check[]`/`next*[]` by `classCount` (`K`) sentinel entries
    // so `check[base[state] + ec]` never requires a bounds check.
    ensureCapacity(maxBase + classCount);

    table = ScannerTable.rowDisplacement(
      asciiEc: asciiEc,
      bmpHigh: bmpHigh,
      bmpLow: bmpLow,
      classCount: classCount,
      startOfInput: irToTable[starts.startOfInput],
      afterLineTerminator: irToTable[starts.afterLineTerminator],
      afterWord: irToTable[starts.afterWord],
      afterUnicodeIgnoreCaseWord: irToTable[starts.afterUnicodeIgnoreCaseWord],
      afterLeadSurrogate: irToTable[starts.afterLeadSurrogate],
      afterNonWord: irToTable[starts.afterNonWord],
      unicode: ir.unicode,
      unicodeIgnoreCaseWordBoundary: ir.unicodeIgnoreCaseWordBoundary,
      needsMarker: ir.needsMarker,
      isLongestMatch: isLongestMatch,
      registerCount: registerCount,
      maxSpecial: maxSpecialIndex,
      stateAcceptRule: stateAcceptRule,
      stateAcceptTag: stateAcceptTag,
      stateEofAcceptRule: stateEofAcceptRule,
      stateEofAcceptTag: stateEofAcceptTag,
      base: base,
      check: Uint16List.fromList(checkCodes),
      nextState: Uint16List.fromList(nextStateCodes),
      defaultState: defaultState,
      defaultTag: hasDefaultTag ? defaultTagCodes : null,
      nextTag: hasNextTag ? Uint16List.fromList(nextTagCodes) : null,
      nextLookaheadRule: hasNextLaRule
          ? Uint16List.fromList(nextLaRuleCodes)
          : null,
      nextLookaheadTag: hasNextLaTag
          ? Uint16List.fromList(nextLaTagCodes)
          : null,
      tagCmdOffsets: tagCmdOffsets,
      tagCmdOps: tagCmdOps,
      ruleMatchEndReg: ruleMatchEndReg,
    );
  }

  validateScannerTable(table);
  return table;
}

/// Emits Dart source code for [ir] in `ScannerMode.table`.
///
/// When [binding] is non-null, emits a concrete `part`-compatible
/// `Scanner<T>` / `Scanner<void>` subclass requiring only
/// `import 'package:re2dart/re2dart.dart';` in the enclosing library.
/// When [binding] is `null`, emits a self-contained Dart library defining
/// [standaloneClassName] with `matchAsPrefix(String source, [int start = 0])`.
String emitDartTable(
  ScannerIr ir, {
  TableLayout layout = TableLayout.auto,
  ScannerBindingSpec? binding,
  String standaloneClassName = 'GeneratedScanner',
}) {
  final table = buildScannerTable(ir, layout: layout);
  if (binding != null) {
    validateScannerBindingSpec(
      ruleCount: ir.rules.length,
      ruleCaptureCounts: <int>[for (final r in ir.rules) r.captures.length],
      ruleNames: <String>[for (final r in ir.rules) r.name],
      binding: binding,
    );
    return _emitBoundTableScanner(ir, table, binding);
  }
  if (standaloneClassName.isEmpty) {
    throw const ScannerCompileException(
      'standaloneClassName must not be empty.',
    );
  }
  return _emitStandaloneTableScanner(ir, table, standaloneClassName);
}

String _emitBoundTableScanner(
  ScannerIr ir,
  ScannerTable table,
  ScannerBindingSpec binding,
) {
  final out = StringBuffer();
  out.writeln(
    'final class ${binding.generatedClassName} extends ${binding.className} {',
  );
  emitBoundConstructorDecl(out, binding);

  final used = reservedScannerNames(binding);
  final pfx = freshPrivatePrefix(used);
  final endVar = freshLocalName('end', used);
  final startVar = freshLocalName('start', used);

  if (ir.rules.isEmpty) {
    out.writeln();
    out.writeln('  @override');
    out.writeln('  ${boundScanReturnType(binding)} scan() {');
    out.writeln('    final $endVar = source.length;');
    out.writeln('    if (position < $endVar) {');
    out.writeln('      final $startVar = position;');
    emitUnmatchedSpanCall(
      out,
      unicode: ir.unicode,
      srcExpr: 'source',
      startExpr: startVar,
      endExpr: endVar,
      usedLocals: used,
      indent: '      ',
    );
    out.writeln('    }');
    if (!binding.isVoidScanner) {
      out.writeln('    return null;');
    }
    out.writeln('  }');
    out.writeln('}');
    return out.toString();
  }

  out.writeln();
  _emitScannerTableField(out, table, fieldDecl: 'static final ${pfx}Table =');
  out.writeln();
  final hasRegsField = table.registerCount > 0;
  if (hasRegsField) {
    out.writeln('  final ${pfx}Regs = createTableRegisters(${pfx}Table)!;');
  }
  out.writeln('  final ${pfx}MatchOut = createTableMatchOut();');
  out.writeln();

  final tableVar = freshLocalName('table', used);
  final ruleIdVar = freshLocalName('ruleId', used);
  final endPosVar = freshLocalName('endPos', used);

  out.writeln('  @override');
  out.writeln('  ${boundScanReturnType(binding)} scan() {');
  out.writeln('    final $endVar = source.length;');
  out.writeln('    if (position >= $endVar) {');
  out.writeln(binding.isVoidScanner ? '      return;' : '      return null;');
  out.writeln('    }');
  out.writeln('    final $tableVar = ${pfx}Table;');
  out.writeln('    while (position < $endVar) {');
  out.writeln('      final $startVar = position;');
  final regsArg = hasRegsField ? '${pfx}Regs' : 'null';
  out.writeln(
    '      final $ruleIdVar = runTableMatchAt('
    '$tableVar, source, $startVar, $regsArg, ${pfx}MatchOut);',
  );
  out.writeln('      if ($ruleIdVar < 0) {');
  emitUnmatchedSpanCall(
    out,
    unicode: ir.unicode,
    srcExpr: 'source',
    startExpr: startVar,
    endExpr: endVar,
    usedLocals: used,
    indent: '        ',
  );
  out.writeln('      }');
  out.writeln('      final $endPosVar = ${pfx}MatchOut[1];');
  out.writeln('      position = $endPosVar;');
  out.writeln('      setMatchRange($startVar, $endPosVar);');
  out.writeln('      switch ($ruleIdVar) {');
  for (var i = 0; i < binding.rules.length; i++) {
    final ruleBind = binding.rules[i];
    final irRule = ir.rules[i];
    out.writeln('        case $i:');
    final argExprs = <String>[];
    for (final param in ruleBind.params) {
      final cap = irRule.captures.firstWhere(
        (c) => c.group == param.captureGroup,
      );
      argExprs.add(
        formatRegCaptureArg(
          param: param,
          srcExpr: 'source',
          startExpr: '${pfx}Regs[${cap.startReg}]',
          endExpr: '${pfx}Regs[${cap.endReg}]',
        ),
      );
    }
    emitRuleActionDispatch(
      out,
      rule: ruleBind,
      argExprs: argExprs,
      usedLocals: Set<String>.of(used),
      indent: '          ',
      tokenType: binding.tokenType,
    );
  }
  out.writeln('      }');
  out.writeln('    }');
  if (!binding.isVoidScanner) {
    out.writeln('    return null;');
  }
  out.writeln('  }');
  out.writeln('}');
  return out.toString();
}

String _emitStandaloneTableScanner(
  ScannerIr ir,
  ScannerTable table,
  String className,
) {
  final pfx = freshPrivatePrefix(<String>{className});
  final out = StringBuffer();
  out.writeln("import 'package:re2dart/re2dart.dart';");
  out.writeln();
  out.writeln('final class $className {');
  out.writeln('  $className();');
  out.writeln();
  _emitScannerTableField(
    out,
    table,
    fieldDecl: 'static final ScannerTable table =',
  );
  out.writeln();
  final hasRegsField = table.registerCount > 0;
  if (hasRegsField) {
    out.writeln('  final ${pfx}Regs = createTableRegisters(table)!;');
  }
  out.writeln('  final ${pfx}MatchOut = createTableMatchOut();');
  out.writeln();
  final regsArg = hasRegsField ? '${pfx}Regs' : 'null';

  out.writeln(
    '  ({int ruleId, int start, int end, List<(int, int)?> captures})?',
  );
  out.writeln('  matchAsPrefix(String source, [int start = 0]) {');
  out.writeln(
    '    final ruleId = runTableMatch('
    'table, source, start, $regsArg, ${pfx}MatchOut);',
  );
  out.writeln('    if (ruleId < 0) {');
  out.writeln('      return null;');
  out.writeln('    }');
  out.writeln('    return ${pfx}BuildResult(ruleId);');
  out.writeln('  }');
  out.writeln();
  out.writeln(
    '  ({int ruleId, int start, int end, List<(int, int)?> captures})?',
  );
  out.writeln('  matchAt(String source, [int start = 0]) {');
  out.writeln(
    '    final ruleId = runTableMatchAt('
    'table, source, start, $regsArg, ${pfx}MatchOut);',
  );
  out.writeln('    if (ruleId < 0) {');
  out.writeln('      return null;');
  out.writeln('    }');
  out.writeln('    return ${pfx}BuildResult(ruleId);');
  out.writeln('  }');
  out.writeln();
  out.writeln(
    '  ({int ruleId, int start, int end, List<(int, int)?> captures})',
  );
  out.writeln('  ${pfx}BuildResult(int ruleId) {');

  final rulesWithCaptures = <IrRule>[
    for (final r in ir.rules)
      if (r.captures.isNotEmpty) r,
  ];
  if (rulesWithCaptures.isEmpty) {
    out.writeln('    return (');
    out.writeln('      ruleId: ruleId,');
    out.writeln('      start: ${pfx}MatchOut[0],');
    out.writeln('      end: ${pfx}MatchOut[1],');
    out.writeln('      captures: const <(int, int)?>[],');
    out.writeln('    );');
  } else {
    out.writeln('    final captures = switch (ruleId) {');
    for (final r in rulesWithCaptures) {
      out.writeln('      ${r.id} => <(int, int)?>[');
      for (final cap in r.captures) {
        final s = '${pfx}Regs[${cap.startReg}]';
        final e = '${pfx}Regs[${cap.endReg}]';
        out.writeln('        $s >= 0 && $e >= 0 ? ($s, $e) : null,');
      }
      out.writeln('      ],');
    }
    out.writeln('      _ => const <(int, int)?>[],');
    out.writeln('    };');
    out.writeln('    return (');
    out.writeln('      ruleId: ruleId,');
    out.writeln('      start: ${pfx}MatchOut[0],');
    out.writeln('      end: ${pfx}MatchOut[1],');
    out.writeln('      captures: captures,');
    out.writeln('    );');
  }
  out.writeln('  }');
  out.writeln('}');
  return out.toString();
}

void _emitScannerTableField(
  StringBuffer out,
  ScannerTable table, {
  required String fieldDecl,
}) {
  final ctor = table.isRowDisplacement
      ? 'ScannerTable.rowDisplacement'
      : 'ScannerTable.equivalenceStride';
  out.writeln('  $fieldDecl $ctor(');
  _emitTableArg(out, 'asciiEc', table.asciiEc);
  _emitTableArg(out, 'bmpHigh', table.bmpHigh);
  _emitTableArg(out, 'bmpLow', table.bmpLow);
  out.writeln('    classCount: ${table.classCount},');
  if (!table.isRowDisplacement) {
    out.writeln('    strideShift: ${table.strideShift},');
  }
  out.writeln('    startOfInput: ${table.startOfInput},');
  out.writeln('    afterLineTerminator: ${table.afterLineTerminator},');
  out.writeln('    afterWord: ${table.afterWord},');
  if (table.afterUnicodeIgnoreCaseWord != table.afterWord) {
    out.writeln(
      '    afterUnicodeIgnoreCaseWord: ${table.afterUnicodeIgnoreCaseWord},',
    );
  }
  out.writeln('    afterLeadSurrogate: ${table.afterLeadSurrogate},');
  out.writeln('    afterNonWord: ${table.afterNonWord},');
  out.writeln('    unicode: ${table.unicode},');
  if (table.unicodeIgnoreCaseWordBoundary) {
    out.writeln('    unicodeIgnoreCaseWordBoundary: true,');
  }
  out.writeln('    needsMarker: ${table.needsMarker},');
  out.writeln('    isLongestMatch: ${table.isLongestMatch},');
  out.writeln('    registerCount: ${table.registerCount},');
  out.writeln('    maxSpecial: ${table.maxSpecial},');
  _emitTableArg(out, 'stateAcceptRule', table.stateAcceptRule);
  if (table.stateAcceptTag != null) {
    _emitTableArg(out, 'stateAcceptTag', table.stateAcceptTag!);
  }
  _emitTableArg(out, 'stateEofAcceptRule', table.stateEofAcceptRule);
  if (table.stateEofAcceptTag != null) {
    _emitTableArg(out, 'stateEofAcceptTag', table.stateEofAcceptTag!);
  }
  if (!table.isRowDisplacement) {
    _emitTableArg(out, 'trans', table.trans);
    if (table.transTag != null) {
      _emitTableArg(out, 'transTag', table.transTag!);
    }
    if (table.transLookaheadRule != null) {
      _emitTableArg(out, 'transLookaheadRule', table.transLookaheadRule!);
    }
    if (table.transLookaheadTag != null) {
      _emitTableArg(out, 'transLookaheadTag', table.transLookaheadTag!);
    }
  } else {
    _emitTableArg(out, 'base', table.base);
    _emitTableArg(out, 'check', table.check);
    _emitTableArg(out, 'nextState', table.nextState);
    _emitTableArg(out, 'defaultState', table.defaultState);
    if (table.defaultTag != null) {
      _emitTableArg(out, 'defaultTag', table.defaultTag!);
    }
    if (table.nextTag != null) {
      _emitTableArg(out, 'nextTag', table.nextTag!);
    }
    if (table.nextLookaheadRule != null) {
      _emitTableArg(out, 'nextLookaheadRule', table.nextLookaheadRule!);
    }
    if (table.nextLookaheadTag != null) {
      _emitTableArg(out, 'nextLookaheadTag', table.nextLookaheadTag!);
    }
  }
  if (table.tagCmdOffsets != null) {
    _emitTableArg(out, 'tagCmdOffsets', table.tagCmdOffsets!);
  }
  if (table.tagCmdOps != null) {
    _emitTableArg(out, 'tagCmdOps', table.tagCmdOps!);
  }
  if (table.ruleMatchEndReg != null) {
    _emitTableArg(out, 'ruleMatchEndReg', table.ruleMatchEndReg!);
  }
  out.writeln('  );');
}

void _emitTableArg(StringBuffer out, String name, Uint16List values) {
  final prefix = '    $name: ';
  final expr = formatDecodeScannerTableExpr(
    values,
    argIndent: 6,
    firstLinePrefixLength: prefix.length,
  );
  out.writeln('$prefix$expr,');
}

void _check16Bit(int value, String label) {
  if (value < 0 || value > ScannerTable.maxTableValue) {
    throw ScannerCompileException(
      'Scanner $label ($value) exceeds 16-bit table limit '
      '(${ScannerTable.maxTableValue}).',
    );
  }
}

bool _preferDefaultPair((int, int) candidate, (int, int) current) {
  if (candidate == (0, 0) && current != (0, 0)) return true;
  if (current == (0, 0) && candidate != (0, 0)) return false;
  if (candidate.$1 != current.$1) return candidate.$1 < current.$1;
  return candidate.$2 < current.$2;
}

final class _RowDispEntry {
  const _RowDispEntry({
    required this.ec,
    required this.target,
    required this.tag,
    required this.laRule,
    required this.laTag,
  });

  final int ec;
  final int target;
  final int tag;
  final int laRule;
  final int laTag;
}

// ---------------------------------------------------------------------------
// Package-internal shared helpers for `emit_dart_{table,code,regexp}.dart`
// ---------------------------------------------------------------------------

/// Formats [values] as a `decodeScannerTable('...')` call wrapped cleanly
/// across adjacent ASCII Base64 string literals within [maxLineLength] columns.
String formatDecodeScannerTableExpr(
  Uint16List values, {
  required int argIndent,
  int firstLinePrefixLength = 0,
  int trailingChars = 1,
  int maxLineLength = 80,
}) {
  final b64 = encodeScannerTable(values);
  final singleLine = "decodeScannerTable('$b64')";
  if (firstLinePrefixLength > 0 &&
      firstLinePrefixLength + singleLine.length + trailingChars <=
          maxLineLength) {
    return singleLine;
  }
  final chunkIndent = ' ' * argIndent;
  final closeIndent = ' ' * (argIndent - 2);
  final maxChunk = math.min(68, maxLineLength - argIndent - 3);
  final buf = StringBuffer('decodeScannerTable(\n');
  if (b64.isEmpty) {
    buf.writeln("$chunkIndent'',");
  } else {
    for (var i = 0; i < b64.length; i += maxChunk) {
      final end = i + maxChunk < b64.length ? i + maxChunk : b64.length;
      final comma = end == b64.length ? ',' : '';
      buf.writeln("$chunkIndent'${b64.substring(i, end)}'$comma");
    }
  }
  buf.write('$closeIndent)');
  return buf.toString();
}

/// Validates [binding] against compiled rule counts and capture group counts.
void validateScannerBindingSpec({
  required int ruleCount,
  required List<int> ruleCaptureCounts,
  required List<String> ruleNames,
  required ScannerBindingSpec binding,
}) {
  if (binding.className.isEmpty) {
    throw const ScannerCompileException(
      'ScannerBindingSpec.className must not be empty.',
    );
  }
  if (binding.generatedClassName.isEmpty) {
    throw const ScannerCompileException(
      'ScannerBindingSpec.generatedClassName must not be empty.',
    );
  }
  if (binding.tokenType.isEmpty) {
    throw const ScannerCompileException(
      'ScannerBindingSpec.tokenType must not be empty.',
    );
  }
  if (binding.rules.length != ruleCount) {
    throw ScannerCompileException(
      'ScannerBindingSpec.rules length (${binding.rules.length}) does not '
      'match compiled rule count ($ruleCount).',
    );
  }

  final ctorParams = binding.constructorParams;
  if (ctorParams != null) {
    final seenNames = <String>{};
    var sawOptPositional = false;
    var sawNamed = false;
    for (final p in ctorParams) {
      if (p.name.isEmpty) {
        throw const ScannerCompileException(
          'ConstructorParamBinding.name must not be empty.',
        );
      }
      if (!seenNames.add(p.name)) {
        throw ScannerCompileException(
          'Duplicate constructor parameter "${p.name}" in ScannerBindingSpec.',
        );
      }
      switch (p.kind) {
        case ConstructorParamKind.requiredPositional:
          if (sawOptPositional || sawNamed) {
            throw ScannerCompileException(
              'Required positional parameter "${p.name}" cannot follow '
              'optional or named constructor parameters.',
            );
          }
        case ConstructorParamKind.optionalPositional:
          if (sawNamed) {
            throw const ScannerCompileException(
              'ConstructorParamBinding cannot mix optional positional and '
              'named parameters.',
            );
          }
          sawOptPositional = true;
        case ConstructorParamKind.requiredNamed:
        case ConstructorParamKind.optionalNamed:
          if (sawOptPositional) {
            throw const ScannerCompileException(
              'ConstructorParamBinding cannot mix optional positional and '
              'named parameters.',
            );
          }
          sawNamed = true;
      }
    }
  }

  for (var i = 0; i < ruleCount; i++) {
    final ruleBind = binding.rules[i];
    final ruleName = ruleNames[i];
    if (ruleBind.methodName.isEmpty) {
      throw ScannerCompileException(
        'RuleActionBinding.methodName must not be empty.',
        ruleName: ruleName,
      );
    }
    if (binding.isVoidScanner &&
        ruleBind.returnKind != RuleReturnKind.voidSkip) {
      throw ScannerCompileException(
        'Scanner<void> rule "${ruleBind.methodName}" must use '
        'RuleReturnKind.voidSkip.',
        ruleName: ruleName,
      );
    }
    final maxGroup = ruleCaptureCounts[i];
    for (final param in ruleBind.params) {
      if (param.paramName.isEmpty) {
        throw ScannerCompileException(
          'CaptureParamBinding.paramName must not be empty.',
          ruleName: ruleName,
        );
      }
      if (param.captureGroup < 1 || param.captureGroup > maxGroup) {
        throw ScannerCompileException(
          'Parameter "${param.paramName}" binds out-of-range capture group '
          '${param.captureGroup} (rule has $maxGroup captures).',
          ruleName: ruleName,
        );
      }
    }
  }
}

/// Returns reserved identifier names to avoid local-variable shadowing inside
/// generated `Scanner<T>` subclasses.
Set<String> reservedScannerNames(ScannerBindingSpec? binding) {
  final reserved = <String>{
    'source',
    'file',
    'position',
    'matchStart',
    'matchEnd',
    'match',
    'setMatchRange',
    'parseIntCapture',
    'scan',
    'onUnmatched',
  };
  if (binding != null) {
    reserved
      ..add(binding.className)
      ..add(binding.generatedClassName);
    if (binding.constructorParams != null) {
      for (final p in binding.constructorParams!) {
        reserved.add(p.name);
      }
    }
    for (final r in binding.rules) {
      reserved.add(r.methodName);
      for (final p in r.params) {
        reserved.add(p.paramName);
      }
    }
  }
  return reserved;
}

/// Allocates a collision-free private member prefix (`'_re2'`, `'_re2x0'`,
/// ...) that is not a prefix of any identifier in [used].
String freshPrivatePrefix(Set<String> used) {
  var candidate = '_re2';
  var idx = 0;
  while (used.any((name) => name.startsWith(candidate))) {
    candidate = '_re2x$idx';
    idx++;
  }
  return candidate;
}

/// Allocates a collision-free local identifier without a leading underscore.
String freshLocalName(String preferred, Set<String> used) {
  if (used.add(preferred)) {
    return preferred;
  }
  var idx = 0;
  while (true) {
    final candidate = '$preferred$idx';
    if (used.add(candidate)) {
      return candidate;
    }
    idx++;
  }
}

/// Emits the forwarding super-constructor declaration on a bound subclass.
void emitBoundConstructorDecl(StringBuffer out, ScannerBindingSpec binding) {
  final paramsBuf = StringBuffer();
  final ctorParams = binding.constructorParams;
  if (ctorParams == null) {
    if (binding.hasSourceUrlParam) {
      paramsBuf.write('super.source, {super.sourceUrl}');
    } else {
      paramsBuf.write('super.source');
    }
  } else {
    final reqPos = <String>[];
    final optPos = <String>[];
    final named = <String>[];
    for (final p in ctorParams) {
      switch (p.kind) {
        case ConstructorParamKind.requiredPositional:
          reqPos.add('super.${p.name}');
        case ConstructorParamKind.optionalPositional:
          optPos.add('super.${p.name}');
        case ConstructorParamKind.requiredNamed:
          named.add('required super.${p.name}');
        case ConstructorParamKind.optionalNamed:
          named.add('super.${p.name}');
      }
    }
    final parts = <String>[
      ...reqPos,
      if (optPos.isNotEmpty) '[${optPos.join(', ')}]',
      if (named.isNotEmpty) '{${named.join(', ')}}',
    ];
    paramsBuf.write(parts.join(', '));
  }

  final suffix = binding.constructorName.isEmpty
      ? ';'
      : ' : super.${binding.constructorName}();';
  out.writeln('  ${binding.generatedClassName}($paramsBuf)$suffix');
}

/// Computes the return type of `@override scan()` on a bound subclass.
String boundScanReturnType(ScannerBindingSpec binding) {
  if (binding.isVoidScanner) {
    return 'void';
  }
  final t = binding.tokenType;
  if (t == 'Null' ||
      t == 'dynamic' ||
      t.endsWith('?') ||
      (binding.isTokenTypeNullable ?? false)) {
    return t;
  }
  return '$t?';
}

/// Emits the `onUnmatched(file.span(...))` call with exact UTF-16 astral
/// surrogate-pair span width (`2` when `unicode: true` and valid surrogate
/// pair, else `1`).
void emitUnmatchedSpanCall(
  StringBuffer out, {
  required bool unicode,
  required String srcExpr,
  required String startExpr,
  required String endExpr,
  required Set<String> usedLocals,
  required String indent,
}) {
  if (!unicode) {
    out.writeln('${indent}onUnmatched(file.span($startExpr, $startExpr + 1));');
    return;
  }
  final unmatchedEndVar = freshLocalName('unmatchedEnd', usedLocals);
  out.writeln(
    '${indent}final $unmatchedEndVar = $startExpr + 1 < $endExpr &&',
  );
  out.writeln(
    '$indent        ($srcExpr.codeUnitAt($startExpr) & 0xFC00) == 0xD800 &&',
  );
  out.writeln(
    '$indent        ($srcExpr.codeUnitAt($startExpr + 1) & 0xFC00) == 0xDC00',
  );
  out.writeln('$indent    ? $startExpr + 2');
  out.writeln('$indent    : $startExpr + 1;');
  out.writeln('${indent}onUnmatched(file.span($startExpr, $unmatchedEndVar));');
}

/// Formats a register-backed capture argument expression for [param].
String formatRegCaptureArg({
  required CaptureParamBinding param,
  required String srcExpr,
  required String startExpr,
  required String endExpr,
}) {
  final conv = switch (param.dartType) {
    CaptureDartType.fileSpan ||
    CaptureDartType.sourceSpan => 'file.span($startExpr, $endExpr)',
    CaptureDartType.string => '$srcExpr.substring($startExpr, $endExpr)',
    CaptureDartType.intType =>
      param.needsOverflowCheck
          ? 'parseIntCapture('
                '$srcExpr.substring($startExpr, $endExpr), '
                '$startExpr, '
                '$endExpr)'
          : 'int.parse($srcExpr.substring($startExpr, $endExpr))',
    CaptureDartType.doubleType =>
      'double.parse($srcExpr.substring($startExpr, $endExpr))',
    CaptureDartType.bigIntType =>
      'BigInt.parse($srcExpr.substring($startExpr, $endExpr))',
  };
  final valueExpr = param.isNullable
      ? '$startExpr >= 0 && $endExpr >= 0 ? $conv : null'
      : conv;
  return param.isNamed ? '${param.paramName}: $valueExpr' : valueExpr;
}

/// Emits the call to [rule]'s action method according to [RuleReturnKind].
void emitRuleActionDispatch(
  StringBuffer out, {
  required RuleActionBinding rule,
  required List<String> argExprs,
  required Set<String> usedLocals,
  required String indent,
  String? tokenType,
}) {
  final call = 'super.${rule.methodName}(${argExprs.join(', ')})';
  switch (rule.returnKind) {
    case RuleReturnKind.value:
      out.writeln('${indent}return $call;');
    case RuleReturnKind.nullableValue:
      if (tokenType == 'Null') {
        out.writeln('$indent$call;');
        break;
      }
      final resVar = freshLocalName('result', usedLocals);
      out.writeln('${indent}final $resVar = $call;');
      out.writeln('${indent}if ($resVar != null) {');
      out.writeln('$indent  return $resVar;');
      out.writeln('$indent}');
    case RuleReturnKind.voidSkip:
      out.writeln('$indent$call;');
  }
}
