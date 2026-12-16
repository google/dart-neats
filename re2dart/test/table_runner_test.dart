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

import 'dart:typed_data';

import 'package:re2dart/re2dart.dart';
import 'package:re2dart/src/dfa/ir.dart';
import 'package:test/test.dart';

/// Builds a contiguous [IrAlphabet] over `[0, 65536)` with class `1` as default
/// and explicit `(start, end, classId)` overrides (`classId >= 2`).
IrAlphabet _buildAlphabet(List<(int start, int end, int classId)> overrides) {
  final table = Uint16List(65536)..fillRange(0, 65536, 1);
  var maxClass = 1;
  for (final (start, end, classId) in overrides) {
    if (classId > maxClass) {
      maxClass = classId;
    }
    for (var cp = start; cp < end; cp++) {
      table[cp] = classId;
    }
  }
  final ranges = <IrAlphabetRange>[];
  var runStart = 0;
  var runClass = table[0];
  for (var i = 1; i < 65536; i++) {
    if (table[i] != runClass) {
      ranges.add(IrAlphabetRange(start: runStart, end: i, classId: runClass));
      runStart = i;
      runClass = table[i];
    }
  }
  ranges.add(IrAlphabetRange(start: runStart, end: 65536, classId: runClass));
  return IrAlphabet(classCount: maxClass + 1, ranges: ranges);
}

/// Lowers any canonical [ScannerIr] into a validated [ScannerTable] using either
/// `equivalenceStride` or Tarjan-Yao `rowDisplacement` layout.
ScannerTable lowerIrToScannerTable(
  ScannerIr ir, {
  required bool rowDisplacement,
}) {
  ir.validate();

  // 1. Expand alphabet into 128-unit ASCII + deduplicated 64-unit BMP 2-stage table.
  final ecOfUnit = Uint16List(65536);
  for (final r in ir.alphabet.ranges) {
    ecOfUnit.fillRange(r.start, r.end, r.classId);
  }
  final asciiEc = ecOfUnit.sublist(0, 128);
  final blockToIndex = <String, int>{};
  final bmpHighCodes = Uint16List(1024);
  final bmpLowCodes = <int>[];
  for (var block = 0; block < 1024; block++) {
    final start = block * 64;
    final slice = ecOfUnit.sublist(start, start + 64);
    final key = String.fromCharCodes(slice);
    final existing = blockToIndex[key];
    if (existing != null) {
      bmpHighCodes[block] = existing;
    } else {
      final idx = blockToIndex.length;
      blockToIndex[key] = idx;
      bmpHighCodes[block] = idx;
      bmpLowCodes.addAll(slice);
    }
  }
  final bmpHigh = bmpHighCodes;
  final bmpLow = Uint16List.fromList(bmpLowCodes);

  // 2. Shuffle states: 0 = DEAD, 1..maxSpecialIndex = saveMarker, rest = normal.
  final stateCount = ir.states.length;
  final irToTable = List<int>.filled(stateCount, 0);
  final tableToIr = List<int>.filled(stateCount + 1, -1);
  var nextIdx = 1;
  for (final s in ir.states) {
    if (s.saveMarker) {
      irToTable[s.id] = nextIdx;
      tableToIr[nextIdx] = s.id;
      nextIdx++;
    }
  }
  final maxSpecialIndex = nextIdx - 1;
  for (final s in ir.states) {
    if (!s.saveMarker) {
      irToTable[s.id] = nextIdx;
      tableToIr[nextIdx] = s.id;
      nextIdx++;
    }
  }

  // 3. Encode tag command bytecode (op-index offsets + 3-unit ops).
  final hasTags = ir.tagCommands.length > 1;
  Uint16List? tagCmdOffsets;
  Uint16List? tagCmdOps;
  if (hasTags) {
    final offsets = <int>[0];
    final ops = <int>[];
    var opCount = 0;
    for (final cmd in ir.tagCommands) {
      for (final op in cmd) {
        final kind = switch (op.op) {
          IrTagOpKind.setPos => ScannerTable.opSetPos,
          IrTagOpKind.setNeg => ScannerTable.opSetNeg,
          IrTagOpKind.copy => ScannerTable.opCopy,
        };
        ops
          ..add(kind)
          ..add(op.dst)
          ..add(op.src ?? 0);
        opCount++;
      }
      offsets.add(opCount);
    }
    tagCmdOffsets = Uint16List.fromList(offsets);
    tagCmdOps = Uint16List.fromList(ops);
  }

  // 4. Per-state acceptance tables (index 0 = DEAD = 0).
  final acceptRuleCodes = Uint16List(stateCount + 1);
  final acceptTagCodes = Uint16List(stateCount + 1);
  final eofRuleCodes = Uint16List(stateCount + 1);
  final eofTagCodes = Uint16List(stateCount + 1);
  var hasStateAcceptTags = false;
  var hasStateEofTags = false;
  for (var tIdx = 1; tIdx <= stateCount; tIdx++) {
    final s = ir.states[tableToIr[tIdx]];
    if (s.acceptRule != null) {
      acceptRuleCodes[tIdx] = s.acceptRule! + 1;
    }
    if (s.finalTagCmd != 0) {
      acceptTagCodes[tIdx] = s.finalTagCmd;
      hasStateAcceptTags = true;
    }
    if (s.eofAcceptRule != null) {
      eofRuleCodes[tIdx] = s.eofAcceptRule! + 1;
    }
    if (s.eofTagCmd != 0) {
      eofTagCodes[tIdx] = s.eofTagCmd;
      hasStateEofTags = true;
    }
  }
  final stateAcceptRule = acceptRuleCodes;
  final stateAcceptTag = hasStateAcceptTags ? acceptTagCodes : null;
  final stateEofAcceptRule = eofRuleCodes;
  final stateEofAcceptTag = hasStateEofTags ? eofTagCodes : null;

  // 5. Optional ruleMatchEndReg table.
  final hasMatchEndReg = ir.rules.any((r) => r.matchEndReg != null);
  final ruleMatchEndReg = hasMatchEndReg
      ? Uint16List.fromList([
          for (final r in ir.rules) r.matchEndReg ?? ScannerTable.sentinel,
        ])
      : null;

  final classCount = ir.alphabet.classCount;
  final isLongestMatch = ir.matchPolicy == MatchPolicy.longestMatch;

  late final ScannerTable table;
  if (!rowDisplacement) {
    final strideShift = classCount <= 2 ? 1 : (classCount - 1).bitLength;
    final stride = 1 << strideShift;
    int shift(int irId) => irToTable[irId] << strideShift;

    final totalSlots = (stateCount + 1) * stride;
    final transCodes = List<int>.filled(totalSlots, 0);
    final transTagCodes = List<int>.filled(totalSlots, 0);
    final transLaRuleCodes = List<int>.filled(totalSlots, 0);
    final transLaTagCodes = List<int>.filled(totalSlots, 0);
    var hasTransTag = false;
    var hasTransLaRule = false;
    var hasTransLaTag = false;

    for (var tIdx = 1; tIdx <= stateCount; tIdx++) {
      final s = ir.states[tableToIr[tIdx]];
      final rowOffset = tIdx << strideShift;
      for (final tr in s.transitions) {
        final slot = rowOffset | tr.classId;
        if (tr.to != null) {
          transCodes[slot] = shift(tr.to!);
        }
        if (tr.tagCmd != 0) {
          transTagCodes[slot] = tr.tagCmd;
          hasTransTag = true;
        }
        if (tr.lookaheadAcceptRule != null) {
          transLaRuleCodes[slot] = tr.lookaheadAcceptRule! + 1;
          hasTransLaRule = true;
        }
        if (tr.lookaheadTagCmd != 0) {
          transLaTagCodes[slot] = tr.lookaheadTagCmd;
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
      startOfInput: shift(ir.startStates.startOfInput),
      afterLineTerminator: shift(ir.startStates.afterLineTerminator),
      afterWord: shift(ir.startStates.afterWord),
      afterLeadSurrogate: shift(ir.startStates.afterLeadSurrogate),
      afterNonWord: shift(ir.startStates.afterNonWord),
      unicode: ir.unicode,
      unicodeIgnoreCaseWordBoundary: ir.unicodeIgnoreCaseWordBoundary,
      needsMarker: ir.needsMarker,
      isLongestMatch: isLongestMatch,
      registerCount: ir.registerCount,
      maxSpecial: maxSpecialIndex << strideShift,
      stateAcceptRule: stateAcceptRule,
      stateAcceptTag: stateAcceptTag,
      stateEofAcceptRule: stateEofAcceptRule,
      stateEofAcceptTag: stateEofAcceptTag,
      trans: Uint16List.fromList(transCodes),
      transTag: hasTransTag ? Uint16List.fromList(transTagCodes) : null,
      transLookaheadRule: hasTransLaRule
          ? Uint16List.fromList(transLaRuleCodes)
          : null,
      transLookaheadTag: hasTransLaTag
          ? Uint16List.fromList(transLaTagCodes)
          : null,
      tagCmdOffsets: tagCmdOffsets,
      tagCmdOps: tagCmdOps,
      ruleMatchEndReg: ruleMatchEndReg,
    );
  } else {
    // Tarjan-Yao FFD row displacement with joint (to, tagCmd) default strictly
    // over lookaheadAcceptRule == null arcs, plus mandatory K-entry tail padding.
    final baseCodes = List<int>.filled(stateCount + 1, 0);
    final defaultStateCodes = List<int>.filled(stateCount + 1, 0);
    final defaultTagCodes = List<int>.filled(stateCount + 1, 0);
    var hasDefaultTag = false;
    var hasNextTag = false;
    var hasNextLaRule = false;
    var hasNextLaTag = false;

    final nonDefaultRows =
        <int, List<(int ec, int target, int tag, int laRule, int laTag)>>{};

    for (var tIdx = 1; tIdx <= stateCount; tIdx++) {
      final s = ir.states[tableToIr[tIdx]];
      final freq = <(int, int), int>{};
      final rowEntries = <(int, int, int, int)>[];
      for (var ec = 1; ec < classCount; ec++) {
        final tr = s.transitionFor(ec);
        final target = tr?.to != null ? irToTable[tr!.to!] : 0;
        final tag = tr?.tagCmd ?? 0;
        final laRule = tr?.lookaheadAcceptRule != null
            ? tr!.lookaheadAcceptRule! + 1
            : 0;
        final laTag = tr?.lookaheadTagCmd ?? 0;
        rowEntries.add((target, tag, laRule, laTag));
        if (laRule == 0) {
          final pair = (target, tag);
          freq[pair] = (freq[pair] ?? 0) + 1;
        }
      }
      var bestPair = (0, 0);
      var bestCount = -1;
      for (final entry in freq.entries) {
        if (entry.value > bestCount) {
          bestCount = entry.value;
          bestPair = entry.key;
        }
      }
      defaultStateCodes[tIdx] = bestPair.$1;
      defaultTagCodes[tIdx] = bestPair.$2;
      if (bestPair.$2 != 0) {
        hasDefaultTag = true;
      }

      final nonDefault =
          <(int ec, int target, int tag, int laRule, int laTag)>[];
      for (var ec = 1; ec < classCount; ec++) {
        final (target, tag, laRule, laTag) = rowEntries[ec - 1];
        if (laRule != 0 || target != bestPair.$1 || tag != bestPair.$2) {
          nonDefault.add((ec, target, tag, laRule, laTag));
          if (tag != 0) {
            hasNextTag = true;
          }
          if (laRule != 0) {
            hasNextLaRule = true;
          }
          if (laTag != 0) {
            hasNextLaTag = true;
          }
        }
      }
      nonDefaultRows[tIdx] = nonDefault;
    }

    final sortedStates = [for (var i = 1; i <= stateCount; i++) i]
      ..sort(
        (a, b) =>
            nonDefaultRows[b]!.length.compareTo(nonDefaultRows[a]!.length),
      );

    final checkCodes = <int>[];
    final nextStateCodes = <int>[];
    final nextTagCodes = <int>[];
    final nextLaRuleCodes = <int>[];
    final nextLaTagCodes = <int>[];

    void ensureLen(int needed) {
      while (checkCodes.length < needed) {
        checkCodes.add(ScannerTable.sentinel);
        nextStateCodes.add(0);
        nextTagCodes.add(0);
        nextLaRuleCodes.add(0);
        nextLaTagCodes.add(0);
      }
    }

    var maxBase = 0;
    for (final tIdx in sortedStates) {
      final entries = nonDefaultRows[tIdx]!;
      if (entries.isEmpty) {
        baseCodes[tIdx] = 0;
        continue;
      }
      var b = 0;
      while (true) {
        var fits = true;
        for (final (ec, _, _, _, _) in entries) {
          final slot = b + ec;
          if (slot < checkCodes.length &&
              checkCodes[slot] != ScannerTable.sentinel) {
            fits = false;
            break;
          }
        }
        if (fits) {
          break;
        }
        b++;
      }
      baseCodes[tIdx] = b;
      if (b > maxBase) {
        maxBase = b;
      }
      ensureLen(b + classCount);
      for (final (ec, target, tag, laRule, laTag) in entries) {
        final slot = b + ec;
        checkCodes[slot] = tIdx;
        nextStateCodes[slot] = target;
        nextTagCodes[slot] = tag;
        nextLaRuleCodes[slot] = laRule;
        nextLaTagCodes[slot] = laTag;
      }
    }
    // Mandatory K-entry tail padding.
    ensureLen(maxBase + classCount);

    table = ScannerTable.rowDisplacement(
      asciiEc: asciiEc,
      bmpHigh: bmpHigh,
      bmpLow: bmpLow,
      classCount: classCount,
      startOfInput: irToTable[ir.startStates.startOfInput],
      afterLineTerminator: irToTable[ir.startStates.afterLineTerminator],
      afterWord: irToTable[ir.startStates.afterWord],
      afterLeadSurrogate: irToTable[ir.startStates.afterLeadSurrogate],
      afterNonWord: irToTable[ir.startStates.afterNonWord],
      unicode: ir.unicode,
      unicodeIgnoreCaseWordBoundary: ir.unicodeIgnoreCaseWordBoundary,
      needsMarker: ir.needsMarker,
      isLongestMatch: isLongestMatch,
      registerCount: ir.registerCount,
      maxSpecial: maxSpecialIndex,
      stateAcceptRule: stateAcceptRule,
      stateAcceptTag: stateAcceptTag,
      stateEofAcceptRule: stateEofAcceptRule,
      stateEofAcceptTag: stateEofAcceptTag,
      base: Uint16List.fromList(baseCodes),
      check: Uint16List.fromList(checkCodes),
      nextState: Uint16List.fromList(nextStateCodes),
      defaultState: Uint16List.fromList(defaultStateCodes),
      defaultTag: hasDefaultTag ? Uint16List.fromList(defaultTagCodes) : null,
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

/// Asserts that BOTH `equivalenceStride` and `rowDisplacement` tables lowered
/// from [ir] match [interpretScannerIr] identically (ruleId, start, end, and
/// every capture group).
void expectTableMatchesIr(
  ScannerIr ir,
  String input,
  int startPos, {
  bool sticky = true,
  String? reason,
}) {
  final expected = interpretScannerIr(
    ir,
    input,
    startPos,
    stickySurrogateStepBack: sticky,
  );

  for (final isRowDisp in const [false, true]) {
    final table = lowerIrToScannerTable(ir, rowDisplacement: isRowDisp);
    final regs = createTableRegisters(table);
    final matchOut = createTableMatchOut();
    final ruleId = sticky
        ? runTableMatch(table, input, startPos, regs, matchOut)
        : runTableMatchAt(table, input, startPos, regs, matchOut);

    final layoutLabel = isRowDisp ? 'rowDisplacement' : 'equivalenceStride';
    final ctx = '${reason ?? ''} [$layoutLabel, input="$input", pos=$startPos]';
    if (expected == null) {
      expect(ruleId, equals(-1), reason: ctx);
    } else {
      expect(ruleId, equals(expected.ruleId), reason: ctx);
      expect(matchOut[0], equals(expected.start), reason: ctx);
      expect(matchOut[1], equals(expected.end), reason: ctx);
      final caps = <(int, int)?>[
        for (final cap in ir.rules[ruleId].captures)
          if (regs != null && regs[cap.startReg] >= 0 && regs[cap.endReg] >= 0)
            (regs[cap.startReg], regs[cap.endReg])
          else
            null,
      ];
      expect(caps, equals(expected.captures), reason: ctx);
    }
  }
}

void main() {
  group('Table runner parity with interpretScannerIr (both layouts)', () {
    test('1. basic tag-free multi-rule scanner (number / ws / ident)', () {
      // Classes: 2 = digits [0-9], 3 = ws [ \t\n], 4 = letters [a-z], 1 = other.
      final alpha = _buildAlphabet([
        (0x30, 0x3A, 2),
        (0x20, 0x21, 3),
        (0x09, 0x0B, 3),
        (0x61, 0x7B, 4),
      ]);
      final ir = ScannerIr(
        unicode: true,
        matchPolicy: MatchPolicy.longestMatch,
        alphabet: alpha,
        registerCount: 0,
        needsMarker: false,
        rules: [
          IrRule(id: 0, name: 'number'),
          IrRule(id: 1, name: 'ws'),
          IrRule(id: 2, name: 'ident'),
        ],
        startStates: const IrStartStates.uniform(0),
        tagCommands: const [[]],
        states: [
          IrState(
            id: 0,
            transitions: const [
              IrTransition(classId: 2, to: 1),
              IrTransition(classId: 3, to: 2),
              IrTransition(classId: 4, to: 3),
            ],
          ),
          IrState(
            id: 1,
            acceptRule: 0,
            eofAcceptRule: 0,
            transitions: const [IrTransition(classId: 2, to: 1)],
          ),
          IrState(
            id: 2,
            acceptRule: 1,
            eofAcceptRule: 1,
            transitions: const [IrTransition(classId: 3, to: 2)],
          ),
          IrState(
            id: 3,
            acceptRule: 2,
            eofAcceptRule: 2,
            transitions: const [IrTransition(classId: 4, to: 3)],
          ),
        ],
      );

      expectTableMatchesIr(ir, '123 abc', 0);
      expectTableMatchesIr(ir, '123 abc', 3);
      expectTableMatchesIr(ir, '123 abc', 4);
      expectTableMatchesIr(ir, '!', 0);
      expectTableMatchesIr(ir, '', 0);
    });

    test(
      '2. tag ops (setPos, setNeg, copy), register reset & oversized buffer',
      () {
        // Rule 0: (a)|(b) -> capture 1 in (r0, r1), capture 2 in (r2, r3).
        final alpha = _buildAlphabet([
          (0x61, 0x62, 2), // 'a'
          (0x62, 0x63, 3), // 'b'
        ]);
        final ir = ScannerIr(
          unicode: true,
          matchPolicy: MatchPolicy.longestMatch,
          alphabet: alpha,
          registerCount: 4,
          needsMarker: false,
          rules: [
            IrRule(
              id: 0,
              name: 'ab',
              captures: const [
                IrCapture(group: 1, name: 'a', startReg: 0, endReg: 1),
                IrCapture(group: 2, name: 'b', startReg: 2, endReg: 3),
              ],
            ),
          ],
          startStates: const IrStartStates.uniform(0),
          tagCommands: const [
            [],
            [IrTagOp.setPos(0), IrTagOp.setNeg(2), IrTagOp.setNeg(3)],
            [IrTagOp.setPos(1)],
            [IrTagOp.setPos(2), IrTagOp.setNeg(0), IrTagOp.setNeg(1)],
            [IrTagOp.setPos(3)],
          ],
          states: [
            IrState(
              id: 0,
              transitions: const [
                IrTransition(classId: 2, to: 1, tagCmd: 1),
                IrTransition(classId: 3, to: 2, tagCmd: 3),
              ],
            ),
            IrState(
              id: 1,
              acceptRule: 0,
              finalTagCmd: 2,
              eofAcceptRule: 0,
              eofTagCmd: 2,
            ),
            IrState(
              id: 2,
              acceptRule: 0,
              finalTagCmd: 4,
              eofAcceptRule: 0,
              eofTagCmd: 4,
            ),
          ],
        );

        expectTableMatchesIr(ir, 'a', 0);
        expectTableMatchesIr(ir, 'b', 0);

        // Verify consecutive invocations reset registers AND tolerate oversized regs.
        for (final isRowDisp in const [false, true]) {
          final table = lowerIrToScannerTable(ir, rowDisplacement: isRowDisp);
          final oversizedRegs = Int32List(10)..fillRange(0, 10, 999);
          final matchOut = createTableMatchOut();

          expect(
            runTableMatch(table, 'a', 0, oversizedRegs, matchOut),
            equals(0),
          );
          expect(oversizedRegs.sublist(0, 4), equals([0, 1, -1, -1]));
          expect(oversizedRegs[9], equals(999));

          expect(
            runTableMatch(table, 'b', 0, oversizedRegs, matchOut),
            equals(0),
          );
          expect(oversizedRegs.sublist(0, 4), equals([-1, -1, 0, 1]));
        }
      },
    );

    test('3. chained non-idempotent copies + 3-op swap & EOF non-double-exec', () {
      // Tests both:
      //  - 3-op temp swap [copy(2, 0), copy(0, 1), copy(1, 2)] on consuming arc 'b'
      //  - non-idempotent [setPos(2), copy(0, 1), copy(1, 2)] on saveMarker state reaching EOF!
      final alpha = _buildAlphabet([
        (0x61, 0x62, 2), // 'a'
        (0x62, 0x63, 3), // 'b'
      ]);
      final ir = ScannerIr(
        unicode: true,
        matchPolicy: MatchPolicy.longestMatch,
        alphabet: alpha,
        registerCount: 3,
        needsMarker: true,
        rules: [
          IrRule(
            id: 0,
            name: 'swapChain',
            captures: const [
              IrCapture(group: 1, name: 'g', startReg: 0, endReg: 1),
            ],
          ),
        ],
        startStates: const IrStartStates.uniform(0),
        tagCommands: const [
          [],
          [IrTagOp.setPos(0), IrTagOp.setPos(1)], // cmd 1: r0=0, r1=0
          [
            IrTagOp.setPos(2),
            IrTagOp.copy(dst: 0, src: 1),
            IrTagOp.copy(dst: 1, src: 2),
          ], // cmd 2: shift r0<-r1, r1<-pos
          [
            IrTagOp.copy(dst: 2, src: 0),
            IrTagOp.copy(dst: 0, src: 1),
            IrTagOp.copy(dst: 1, src: 2),
          ], // cmd 3: 3-op swap r0 <-> r1
        ],
        states: [
          IrState(
            id: 0,
            acceptRule: 0,
            finalTagCmd: 1,
            eofAcceptRule: 0,
            eofTagCmd: 1,
            saveMarker: true,
            transitions: const [IrTransition(classId: 2, to: 1)],
          ),
          IrState(
            id: 1,
            acceptRule: 0,
            finalTagCmd: 2,
            eofAcceptRule: 0,
            eofTagCmd: 2,
            saveMarker: true,
            transitions: const [IrTransition(classId: 3, to: 2, tagCmd: 3)],
          ),
          IrState(
            id: 2,
            acceptRule: 0,
            finalTagCmd: 0,
            eofAcceptRule: 0,
            eofTagCmd: 0,
          ),
        ],
      );

      // "a": saveMarker state 1 reaches EOF -> cmd 2 MUST run once -> (0, 1)!
      expectTableMatchesIr(ir, 'a', 0);
      // "ab": cmd 2 runs at pos=1 -> (r0=0, r1=1), then 'b' swaps -> (r0=1, r1=0)!
      expectTableMatchesIr(ir, 'ab', 0);
      expect(
        interpretScannerIr(ir, 'a', 0)?.captures,
        equals(const [(0, 1)]),
      );
      expect(
        interpretScannerIr(ir, 'ab', 0)?.captures,
        equals(const [(1, 0)]),
      );
    });

    test('4. start-state saveMarker == true ((?:ab)?)', () {
      final alpha = _buildAlphabet([
        (0x61, 0x62, 2), // 'a'
        (0x62, 0x63, 3), // 'b'
      ]);
      final ir = ScannerIr(
        unicode: true,
        matchPolicy: MatchPolicy.longestMatch,
        alphabet: alpha,
        registerCount: 0,
        needsMarker: true,
        rules: [IrRule(id: 0, name: 'optAb')],
        startStates: const IrStartStates.uniform(0),
        tagCommands: const [[]],
        states: [
          IrState(
            id: 0,
            acceptRule: 0,
            eofAcceptRule: 0,
            saveMarker: true,
            transitions: const [IrTransition(classId: 2, to: 1)],
          ),
          IrState(
            id: 1,
            transitions: const [IrTransition(classId: 3, to: 2)],
          ),
          IrState(id: 2, acceptRule: 0, eofAcceptRule: 0),
        ],
      );

      for (final s in const ['', 'a', 'ax', 'ab', 'abc']) {
        expectTableMatchesIr(ir, s, 0);
      }
    });

    test(
      '5 & 6. pre-step lookahead BEFORE consuming tagCmd + dead-arc lookahead',
      () {
        final alpha = _buildAlphabet([
          (0x61, 0x62, 2), // 'a'
          (0x20, 0x21, 3), // ' '
          (0x21, 0x22, 4), // '!'
        ]);
        final ir = ScannerIr(
          unicode: true,
          matchPolicy: MatchPolicy.longestMatch,
          alphabet: alpha,
          registerCount: 3,
          needsMarker: true,
          rules: [
            IrRule(
              id: 0,
              name: 'preStep',
              captures: const [
                IrCapture(group: 1, name: 'x', startReg: 1, endReg: 2),
              ],
            ),
          ],
          startStates: const IrStartStates.uniform(0),
          tagCommands: const [
            [],
            [IrTagOp.setPos(0)],
            [IrTagOp.copy(dst: 1, src: 0), IrTagOp.setPos(2)],
          ],
          states: [
            IrState(
              id: 0,
              transitions: const [IrTransition(classId: 2, to: 1, tagCmd: 1)],
            ),
            IrState(
              id: 1,
              eofAcceptRule: 0,
              eofTagCmd: 2,
              transitions: const [
                IrTransition(
                  classId: 3,
                  to: 2,
                  tagCmd: 1,
                  lookaheadAcceptRule: 0,
                  lookaheadTagCmd: 2,
                ),
                IrTransition(
                  classId: 4,
                  to: null,
                  lookaheadAcceptRule: 0,
                  lookaheadTagCmd: 2,
                ),
              ],
            ),
            IrState(id: 2),
          ],
        );

        expectTableMatchesIr(ir, 'a ', 0);
        expectTableMatchesIr(ir, 'a!', 0);
        expectTableMatchesIr(ir, 'a', 0);
        expectTableMatchesIr(ir, 'az', 0);
      },
    );

    test(
      '7. dead start state (state == 0) returns -1 even when maxSpecial > 0',
      () {
        final ascii = Uint16List.fromList(List<int>.filled(128, 1));
        final bmpHigh = Uint16List(1024);
        final bmpLow = Uint16List.fromList(List<int>.filled(64, 1));

        for (final maxSpec in const [0, 1]) {
          final eqTable = ScannerTable.equivalenceStride(
            asciiEc: ascii,
            bmpHigh: bmpHigh,
            bmpLow: bmpLow,
            classCount: 2,
            strideShift: 1,
            startOfInput: 0, // DEAD start state!
            afterLineTerminator: 0,
            afterWord: 0,
            afterLeadSurrogate: 0,
            afterNonWord: 0,
            unicode: true,
            needsMarker: maxSpec > 0,
            isLongestMatch: true,
            registerCount: 0,
            maxSpecial: maxSpec << 1,
            stateAcceptRule: Uint16List.fromList(const [0, 1]),
            stateEofAcceptRule: Uint16List.fromList(const [0, 1]),
            trans: Uint16List(4),
          );
          validateScannerTable(eqTable);

          final rdTable = ScannerTable.rowDisplacement(
            asciiEc: ascii,
            bmpHigh: bmpHigh,
            bmpLow: bmpLow,
            classCount: 2,
            startOfInput: 0, // DEAD start state!
            afterLineTerminator: 0,
            afterWord: 0,
            afterLeadSurrogate: 0,
            afterNonWord: 0,
            unicode: true,
            needsMarker: maxSpec > 0,
            isLongestMatch: true,
            registerCount: 0,
            maxSpecial: maxSpec,
            stateAcceptRule: Uint16List.fromList(const [0, 1]),
            stateEofAcceptRule: Uint16List.fromList(const [0, 1]),
            base: Uint16List(2),
            check: Uint16List.fromList(const [0xFFFF, 0xFFFF]),
            nextState: Uint16List(2),
            defaultState: Uint16List(2),
          );
          validateScannerTable(rdTable);

          final out = createTableMatchOut();
          expect(runTableMatch(eqTable, 'abc', 0, null, out), equals(-1));
          expect(runTableMatch(eqTable, '', 0, null, out), equals(-1));
          expect(runTableMatch(rdTable, 'abc', 0, null, out), equals(-1));
          expect(runTableMatch(rdTable, '', 0, null, out), equals(-1));
        }
      },
    );

    test(
      '8. trailing lookahead ruleMatchEndReg competition, tie-break, 3-rule chain, partial & leftmostFirst',
      () {
        final alpha = _buildAlphabet([
          (0x61, 0x62, 2), // 'a'
          (0x62, 0x63, 3), // 'b'
          (0x63, 0x64, 4), // 'c'
          (0x64, 0x65, 5), // 'd'
        ]);

        // 8a. longestMatch: Rule 0 (?<x>a)(?=bc) vs Rule 1 (?<y>ab) sharing (r0, r1)
        //     plus Rule 2 (?<z>abcd) winning on "abcd" (3-rule chain!).
        ScannerIr buildChainIr(MatchPolicy policy) => ScannerIr(
          unicode: true,
          matchPolicy: policy,
          alphabet: alpha,
          registerCount: 3,
          needsMarker: true,
          rules: [
            IrRule(
              id: 0,
              name: 'aBeforeBc',
              matchEndReg: 2,
              captures: const [
                IrCapture(group: 1, name: 'x', startReg: 0, endReg: 1),
              ],
            ),
            IrRule(
              id: 1,
              name: 'ab',
              captures: const [
                IrCapture(group: 1, name: 'y', startReg: 0, endReg: 1),
              ],
            ),
            IrRule(
              id: 2,
              name: 'abcd',
              captures: const [
                IrCapture(group: 1, name: 'z', startReg: 0, endReg: 1),
              ],
            ),
          ],
          startStates: const IrStartStates.uniform(0),
          tagCommands: const [
            [],
            [IrTagOp.setPos(0)],
            [IrTagOp.setPos(2)],
            [IrTagOp.setPos(1)],
            [IrTagOp.copy(dst: 1, src: 2)],
          ],
          states: [
            IrState(
              id: 0,
              transitions: const [IrTransition(classId: 2, to: 1, tagCmd: 1)],
            ),
            IrState(
              id: 1,
              transitions: const [IrTransition(classId: 3, to: 2, tagCmd: 2)],
            ),
            IrState(
              id: 2,
              acceptRule: 1,
              finalTagCmd: 3,
              eofAcceptRule: 1,
              eofTagCmd: 3,
              saveMarker: true,
              transitions: const [IrTransition(classId: 4, to: 3)],
            ),
            IrState(
              id: 3,
              acceptRule: 0,
              finalTagCmd: 4,
              eofAcceptRule: 0,
              eofTagCmd: 4,
              saveMarker: true,
              transitions: const [IrTransition(classId: 5, to: 4)],
            ),
            IrState(
              id: 4,
              acceptRule: 2,
              finalTagCmd: 3,
              eofAcceptRule: 2,
              eofTagCmd: 3,
            ),
          ],
        );

        final longestChain = buildChainIr(MatchPolicy.longestMatch);
        expectTableMatchesIr(longestChain, 'ab', 0);
        expectTableMatchesIr(longestChain, 'abc', 0);
        expectTableMatchesIr(longestChain, 'abcd', 0);
        expect(
          interpretScannerIr(longestChain, 'abc', 0),
          equals(
            IrMatch(ruleId: 1, start: 0, end: 2, captures: const [(0, 2)]),
          ),
        );
        expect(
          interpretScannerIr(longestChain, 'abcd', 0),
          equals(
            IrMatch(ruleId: 2, start: 0, end: 4, captures: const [(0, 4)]),
          ),
        );

        // 8b. leftmostFirst: a(?=bc) overrides ab -> returns [0..1].
        final leftmostChain = buildChainIr(MatchPolicy.leftmostFirst);
        expectTableMatchesIr(leftmostChain, 'abc', 0);
        expect(
          interpretScannerIr(leftmostChain, 'abc', 0),
          equals(
            IrMatch(ruleId: 0, start: 0, end: 1, captures: const [(0, 1)]),
          ),
        );

        // 8c. longestMatch tie-break in BOTH rule orders (ab(?=c) vs ab on "abc").
        ScannerIr buildTieIr({required bool lookaheadFirst}) => ScannerIr(
          unicode: true,
          matchPolicy: MatchPolicy.longestMatch,
          alphabet: alpha,
          registerCount: 1,
          needsMarker: true,
          rules: lookaheadFirst
              ? [
                  IrRule(id: 0, name: 'abBeforeC', matchEndReg: 0),
                  IrRule(id: 1, name: 'ab'),
                ]
              : [
                  IrRule(id: 0, name: 'ab'),
                  IrRule(id: 1, name: 'abBeforeC', matchEndReg: 0),
                ],
          startStates: const IrStartStates.uniform(0),
          tagCommands: const [
            [],
            [IrTagOp.setPos(0)],
          ],
          states: [
            IrState(
              id: 0,
              transitions: const [IrTransition(classId: 2, to: 1)],
            ),
            IrState(
              id: 1,
              transitions: const [IrTransition(classId: 3, to: 2)],
            ),
            IrState(
              id: 2,
              acceptRule: lookaheadFirst ? 1 : 0,
              eofAcceptRule: lookaheadFirst ? 1 : 0,
              saveMarker: true,
              transitions: const [IrTransition(classId: 4, to: 3, tagCmd: 1)],
            ),
            IrState(
              id: 3,
              acceptRule: lookaheadFirst ? 0 : 1,
              eofAcceptRule: lookaheadFirst ? 0 : 1,
            ),
          ],
        );

        final tieA = buildTieIr(lookaheadFirst: true);
        expectTableMatchesIr(tieA, 'abc', 0);
        expect(interpretScannerIr(tieA, 'abc', 0)?.ruleId, equals(0));

        final tieB = buildTieIr(lookaheadFirst: false);
        expectTableMatchesIr(tieB, 'abc', 0);
        expect(interpretScannerIr(tieB, 'abc', 0)?.ruleId, equals(0));

        // 8d. Partial lookahead (regs[matchEndReg] == -1) in BOTH policies!
        for (final policy in MatchPolicy.values) {
          final partial = ScannerIr(
            unicode: true,
            matchPolicy: policy,
            alphabet: alpha,
            registerCount: 1,
            needsMarker: false,
            rules: [IrRule(id: 0, name: 'aBeforeBOrCd', matchEndReg: 0)],
            startStates: const IrStartStates.uniform(0),
            tagCommands: const [
              [],
              [IrTagOp.setPos(0)],
            ],
            states: [
              IrState(
                id: 0,
                transitions: const [
                  IrTransition(classId: 2, to: 1),
                  IrTransition(classId: 4, to: 3),
                ],
              ),
              IrState(
                id: 1,
                transitions: const [IrTransition(classId: 3, to: 2, tagCmd: 1)],
              ),
              IrState(id: 2, acceptRule: 0, eofAcceptRule: 0),
              IrState(
                id: 3,
                transitions: const [IrTransition(classId: 5, to: 4)],
              ),
              IrState(id: 4, acceptRule: 0, eofAcceptRule: 0),
            ],
          );
          expectTableMatchesIr(partial, 'ab', 0);
          expectTableMatchesIr(partial, 'cd', 0);
          expect(interpretScannerIr(partial, 'cd', 0)?.end, equals(2));
        }

        // 8e. Same-rule greedy lookahead captures a(?=(?<g>b*)) in 1-rule & 2-rule scanners.
        final alphaZ = _buildAlphabet([
          (0x61, 0x62, 2), // 'a'
          (0x62, 0x63, 3), // 'b'
          (0x63, 0x64, 4), // 'c'
          (0x64, 0x65, 5), // 'd'
          (0x65, 0x66, 6), // 'e'
          (0x7A, 0x7B, 7), // 'z'
        ]);
        final reBStar = RegExp(r'a(?=(?<g>b*))', unicode: true);
        for (final twoRule in const [false, true]) {
          final ir = ScannerIr(
            unicode: true,
            matchPolicy: MatchPolicy.longestMatch,
            alphabet: alphaZ,
            registerCount: 3,
            needsMarker: true,
            rules: [
              IrRule(
                id: 0,
                name: 'aLookaheadBStar',
                matchEndReg: 0,
                captures: const [
                  IrCapture(group: 1, name: 'g', startReg: 1, endReg: 2),
                ],
              ),
              if (twoRule) IrRule(id: 1, name: 'zDummy'),
            ],
            startStates: const IrStartStates.uniform(0),
            tagCommands: const [
              [],
              [IrTagOp.setPos(0), IrTagOp.setPos(1), IrTagOp.setPos(2)],
              [IrTagOp.setPos(2)],
            ],
            states: [
              IrState(
                id: 0,
                transitions: [
                  const IrTransition(classId: 2, to: 1),
                  if (twoRule) const IrTransition(classId: 7, to: 3),
                ],
              ),
              IrState(
                id: 1,
                acceptRule: 0,
                finalTagCmd: 1,
                eofAcceptRule: 0,
                eofTagCmd: 1,
                saveMarker: true,
                transitions: const [IrTransition(classId: 3, to: 2)],
              ),
              IrState(
                id: 2,
                acceptRule: 0,
                finalTagCmd: 2,
                eofAcceptRule: 0,
                eofTagCmd: 2,
                saveMarker: true,
                transitions: const [IrTransition(classId: 3, to: 2)],
              ),
              if (twoRule) IrState(id: 3, acceptRule: 1, eofAcceptRule: 1),
            ],
          );
          for (final input in const ['abbb', 'abbbx', 'a', 'ax']) {
            expectTableMatchesIr(ir, input, 0);
            final expected = reBStar.matchAsPrefix(input)! as RegExpMatch;
            final actual = interpretScannerIr(ir, input, 0)!;
            expect(actual.end, equals(expected.end));
            final cap = actual.captures.single!;
            expect(
              input.substring(cap.$1, cap.$2),
              equals(expected.namedGroup('g')),
            );
          }
          expect(
            interpretScannerIr(ir, 'abbb', 0),
            equals(
              IrMatch(ruleId: 0, start: 0, end: 1, captures: const [(1, 4)]),
            ),
          );
        }

        // 8f. saveMarker invariance on a(?=(?<tail>b+)) (s2.saveMarker = false vs true, 1-rule & 2-rule).
        final reBPlus = RegExp(r'a(?=(?<tail>b+))', unicode: true);
        for (final twoRule in const [false, true]) {
          ScannerIr buildBPlus(bool s2SaveMarker) => ScannerIr(
            unicode: true,
            matchPolicy: MatchPolicy.longestMatch,
            alphabet: alphaZ,
            registerCount: 3,
            needsMarker: s2SaveMarker,
            rules: [
              IrRule(
                id: 0,
                name: 'aLookaheadBPlus',
                matchEndReg: 0,
                captures: const [
                  IrCapture(group: 1, name: 'tail', startReg: 1, endReg: 2),
                ],
              ),
              if (twoRule) IrRule(id: 1, name: 'zDummy'),
            ],
            startStates: const IrStartStates.uniform(0),
            tagCommands: const [
              [],
              [IrTagOp.setPos(0), IrTagOp.setPos(1)],
              [IrTagOp.setPos(2)],
            ],
            states: [
              IrState(
                id: 0,
                transitions: [
                  const IrTransition(classId: 2, to: 1),
                  if (twoRule) const IrTransition(classId: 7, to: 3),
                ],
              ),
              IrState(
                id: 1,
                transitions: const [IrTransition(classId: 3, to: 2, tagCmd: 1)],
              ),
              IrState(
                id: 2,
                acceptRule: 0,
                finalTagCmd: 2,
                eofAcceptRule: 0,
                eofTagCmd: 2,
                saveMarker: s2SaveMarker,
                transitions: const [IrTransition(classId: 3, to: 2)],
              ),
              if (twoRule) IrState(id: 3, acceptRule: 1, eofAcceptRule: 1),
            ],
          );
          final irFalse = buildBPlus(false);
          final irTrue = buildBPlus(true);
          for (final input in const ['abbb', 'abbbx', 'a', 'ax']) {
            expectTableMatchesIr(irFalse, input, 0);
            expectTableMatchesIr(irTrue, input, 0);
            final mFalse = interpretScannerIr(irFalse, input, 0);
            final mTrue = interpretScannerIr(irTrue, input, 0);
            expect(mTrue, equals(mFalse));
            final expected = reBPlus.matchAsPrefix(input) as RegExpMatch?;
            if (expected == null) {
              expect(mFalse, isNull);
            } else {
              expect(mFalse!.end, equals(expected.end));
              final cap = mFalse.captures.single!;
              expect(
                input.substring(cap.$1, cap.$2),
                equals(expected.namedGroup('tail')),
              );
            }
          }
        }

        // 8g. Same-rule lookahead alternation (?<x>a)b(?=cde)|(?<y>ab)(?=c) (1-rule & 2-rule)
        //     and single-rule a(?=bcde)|ab(?=c) across interpretScannerIr, equivalenceStride,
        //     and rowDisplacement, matching dart:core RegExp.
        final reCaptures = RegExp(
          r'(?<x>a)b(?=cde)|(?<y>ab)(?=c)',
          unicode: true,
        );
        for (final twoRule in const [false, true]) {
          final ir = ScannerIr(
            unicode: true,
            matchPolicy: MatchPolicy.longestMatch,
            alphabet: alphaZ,
            registerCount: 9,
            needsMarker: true,
            rules: [
              IrRule(
                id: 0,
                name: 'altCaptures',
                matchEndReg: 0,
                captures: const [
                  IrCapture(group: 1, name: 'x', startReg: 1, endReg: 2),
                  IrCapture(group: 2, name: 'y', startReg: 3, endReg: 4),
                ],
              ),
              if (twoRule) IrRule(id: 1, name: 'zDummy'),
            ],
            startStates: const IrStartStates.uniform(0),
            tagCommands: const [
              [],
              [IrTagOp.setPos(5), IrTagOp.setPos(7)],
              [IrTagOp.setPos(6)],
              [IrTagOp.setPos(0), IrTagOp.setPos(8)],
              [
                IrTagOp.setNeg(1),
                IrTagOp.setNeg(2),
                IrTagOp.copy(dst: 3, src: 7),
                IrTagOp.copy(dst: 4, src: 8),
              ],
              [
                IrTagOp.copy(dst: 1, src: 5),
                IrTagOp.copy(dst: 2, src: 6),
                IrTagOp.setNeg(3),
                IrTagOp.setNeg(4),
              ],
            ],
            states: [
              IrState(
                id: 0,
                transitions: [
                  const IrTransition(classId: 2, to: 1, tagCmd: 1),
                  if (twoRule) const IrTransition(classId: 7, to: 6),
                ],
              ),
              IrState(
                id: 1,
                transitions: const [IrTransition(classId: 3, to: 2, tagCmd: 2)],
              ),
              IrState(
                id: 2,
                transitions: const [IrTransition(classId: 4, to: 3, tagCmd: 3)],
              ),
              IrState(
                id: 3,
                acceptRule: 0,
                finalTagCmd: 4,
                eofAcceptRule: 0,
                eofTagCmd: 4,
                saveMarker: true,
                transitions: const [IrTransition(classId: 5, to: 4)],
              ),
              IrState(
                id: 4,
                transitions: const [IrTransition(classId: 6, to: 5)],
              ),
              IrState(
                id: 5,
                acceptRule: 0,
                finalTagCmd: 5,
                eofAcceptRule: 0,
                eofTagCmd: 5,
              ),
              if (twoRule) IrState(id: 6, acceptRule: 1, eofAcceptRule: 1),
            ],
          );
          for (final input in const ['abcde', 'abcdx', 'abc', 'ab']) {
            expectTableMatchesIr(ir, input, 0);
            final expected = reCaptures.matchAsPrefix(input) as RegExpMatch?;
            final actual = interpretScannerIr(ir, input, 0);
            if (expected == null) {
              expect(actual, isNull);
            } else {
              expect(actual!.end, equals(expected.end));
              final xCap = actual.captures[0];
              final yCap = actual.captures[1];
              expect(
                xCap == null ? null : input.substring(xCap.$1, xCap.$2),
                equals(expected.namedGroup('x')),
              );
              expect(
                yCap == null ? null : input.substring(yCap.$1, yCap.$2),
                equals(expected.namedGroup('y')),
              );
            }
          }
        }

        // Single-rule trailing lookahead (`ruleMatchEndReg.length == 1`) under
        // both MatchPolicy.leftmostFirst and MatchPolicy.longestMatch
        // (PROJECT.md Decision #5 / T2.7 Subcase C2).
        ScannerIr buildSingleAltIr(MatchPolicy policy) => ScannerIr(
          unicode: true,
          matchPolicy: policy,
          alphabet: alphaZ,
          registerCount: 2,
          needsMarker: true,
          rules: [IrRule(id: 0, name: 'singleAlt', matchEndReg: 0)],
          startStates: const IrStartStates.uniform(0),
          tagCommands: const [
            [],
            [IrTagOp.setPos(1)],
            [IrTagOp.setPos(0)],
            [IrTagOp.copy(dst: 0, src: 1)],
          ],
          states: [
            IrState(
              id: 0,
              transitions: const [IrTransition(classId: 2, to: 1)],
            ),
            IrState(
              id: 1,
              transitions: const [IrTransition(classId: 3, to: 2, tagCmd: 1)],
            ),
            IrState(
              id: 2,
              transitions: const [IrTransition(classId: 4, to: 3, tagCmd: 2)],
            ),
            IrState(
              id: 3,
              acceptRule: 0,
              eofAcceptRule: 0,
              saveMarker: true,
              transitions: const [IrTransition(classId: 5, to: 4)],
            ),
            IrState(
              id: 4,
              transitions: const [IrTransition(classId: 6, to: 5)],
            ),
            IrState(
              id: 5,
              acceptRule: 0,
              finalTagCmd: 3,
              eofAcceptRule: 0,
              eofTagCmd: 3,
            ),
          ],
        );

        final reSingle = RegExp(r'a(?=bcde)|ab(?=c)', unicode: true);
        final singleLeftmost = buildSingleAltIr(MatchPolicy.leftmostFirst);
        for (final input in const ['abcde', 'abcdx', 'abc', 'ab']) {
          expectTableMatchesIr(singleLeftmost, input, 0);
          final expected = reSingle.matchAsPrefix(input);
          final actual = interpretScannerIr(singleLeftmost, input, 0);
          if (expected == null) {
            expect(actual, isNull);
          } else {
            expect(actual!.end, equals(expected.end));
          }
        }

        final singleLongest = buildSingleAltIr(MatchPolicy.longestMatch);
        for (final (input, expectedEnd) in const [
          ('abcde', 2),
          ('abcdx', 2),
          ('abc', 2),
          ('ab', null),
        ]) {
          expectTableMatchesIr(singleLongest, input, 0);
          final actual = interpretScannerIr(singleLongest, input, 0);
          if (expectedEnd == null) {
            expect(actual, isNull);
          } else {
            expect(actual!.end, equals(expectedEnd));
          }
        }

        // Single-rule longestMatch with bestRegs capture preservation across
        // all 3 acceptance sites (stateAccept, transLookahead/nextLookahead,
        // stateEofAccept) in both layouts when a later branch produces a
        // shorter effective candEnd after clobbering capture registers.
        // r0 = matchEndReg, r1..r2 = capture group 1.
        final siteStateAcceptIr = ScannerIr(
          unicode: true,
          matchPolicy: MatchPolicy.longestMatch,
          alphabet: alphaZ,
          registerCount: 4,
          needsMarker: true,
          rules: [
            IrRule(
              id: 0,
              name: 'site1',
              matchEndReg: 0,
              captures: const [
                IrCapture(group: 1, name: 'cap', startReg: 1, endReg: 2),
              ],
            ),
          ],
          startStates: const IrStartStates.uniform(0),
          tagCommands: const [
            [],
            // 1: at pos=0 ('a'): start cap at 0, save early end candidate r3=1
            [IrTagOp.setPos(1)],
            // 2: at pos=1 ('b'): save early end candidate r3=1
            [IrTagOp.setPos(3)],
            // 3: at pos=2 ('c'): set r0=2, r2=2 (ab(?=c) wins [0..2], cap=(0,2))
            [IrTagOp.setPos(0), IrTagOp.setPos(2)],
            // 4: at pos=3 ('d'): clobber r1=3, r2=3 on rejected longer-lookahead path
            [IrTagOp.setPos(1), IrTagOp.setPos(2)],
            // 5: at pos=5 ('e' entered): shorter candEnd r0=r3=1
            [IrTagOp.copy(dst: 0, src: 3)],
          ],
          states: [
            IrState(
              id: 0,
              transitions: const [IrTransition(classId: 2, to: 1, tagCmd: 1)],
            ),
            IrState(
              id: 1,
              transitions: const [IrTransition(classId: 3, to: 2, tagCmd: 2)],
            ),
            IrState(
              id: 2,
              transitions: const [IrTransition(classId: 4, to: 3, tagCmd: 3)],
            ),
            IrState(
              id: 3,
              acceptRule: 0,
              eofAcceptRule: 0,
              saveMarker: true,
              transitions: const [IrTransition(classId: 5, to: 4, tagCmd: 4)],
            ),
            IrState(
              id: 4,
              transitions: const [IrTransition(classId: 6, to: 5)],
            ),
            IrState(
              id: 5,
              acceptRule: 0,
              finalTagCmd: 5,
              eofAcceptRule: 0,
              eofTagCmd: 5,
            ),
          ],
        );
        expectTableMatchesIr(siteStateAcceptIr, 'abcde', 0);
        expectTableMatchesIr(siteStateAcceptIr, 'abcdef', 0);
        expect(
          interpretScannerIr(siteStateAcceptIr, 'abcdef', 0),
          equals(
            IrMatch(ruleId: 0, start: 0, end: 2, captures: const [(0, 2)]),
          ),
        );

        // Site 2: lookaheadAcceptRule on transition (both dead-arc and live-arc)
        // producing shorter candEnd=1 after saveMarker recorded candEnd=2.
        final siteLookaheadIr = ScannerIr(
          unicode: true,
          matchPolicy: MatchPolicy.longestMatch,
          alphabet: alphaZ,
          registerCount: 4,
          needsMarker: true,
          rules: [
            IrRule(
              id: 0,
              name: 'site2',
              matchEndReg: 0,
              captures: const [
                IrCapture(group: 1, name: 'cap', startReg: 1, endReg: 2),
              ],
            ),
          ],
          startStates: const IrStartStates.uniform(0),
          tagCommands: const [
            [],
            [IrTagOp.setPos(1)],
            [IrTagOp.setPos(3)],
            [IrTagOp.setPos(0), IrTagOp.setPos(2)],
            [IrTagOp.setNeg(1), IrTagOp.setNeg(2)],
            [IrTagOp.copy(dst: 0, src: 3)],
          ],
          states: [
            IrState(
              id: 0,
              transitions: const [IrTransition(classId: 2, to: 1, tagCmd: 1)],
            ),
            IrState(
              id: 1,
              transitions: const [IrTransition(classId: 3, to: 2, tagCmd: 2)],
            ),
            IrState(
              id: 2,
              transitions: const [IrTransition(classId: 4, to: 3, tagCmd: 3)],
            ),
            IrState(
              id: 3,
              acceptRule: 0,
              eofAcceptRule: 0,
              saveMarker: true,
              transitions: const [IrTransition(classId: 5, to: 4, tagCmd: 4)],
            ),
            IrState(
              id: 4,
              transitions: const [
                // On 'e' (class 6): dead lookahead accept with shorter candEnd=1
                IrTransition(
                  classId: 6,
                  to: null,
                  lookaheadAcceptRule: 0,
                  lookaheadTagCmd: 5,
                ),
                // On 'a' (class 2): live lookahead accept with shorter candEnd=1
                IrTransition(
                  classId: 2,
                  to: 5,
                  lookaheadAcceptRule: 0,
                  lookaheadTagCmd: 5,
                ),
              ],
            ),
            IrState(id: 5),
          ],
        );
        expectTableMatchesIr(siteLookaheadIr, 'abcde', 0);
        expectTableMatchesIr(siteLookaheadIr, 'abcda', 0);

        // Site 3: eofAcceptRule at EOF producing shorter candEnd=1 after
        // saveMarker recorded candEnd=2 and clobbered capture regs.
        final siteEofIr = ScannerIr(
          unicode: true,
          matchPolicy: MatchPolicy.longestMatch,
          alphabet: alphaZ,
          registerCount: 4,
          needsMarker: true,
          rules: [
            IrRule(
              id: 0,
              name: 'site3',
              matchEndReg: 0,
              captures: const [
                IrCapture(group: 1, name: 'cap', startReg: 1, endReg: 2),
              ],
            ),
          ],
          startStates: const IrStartStates.uniform(0),
          tagCommands: const [
            [],
            [IrTagOp.setPos(1)],
            [IrTagOp.setPos(3)],
            [IrTagOp.setPos(0), IrTagOp.setPos(2)],
            [IrTagOp.setNeg(1), IrTagOp.setNeg(2)],
            [IrTagOp.copy(dst: 0, src: 3)],
          ],
          states: [
            IrState(
              id: 0,
              transitions: const [IrTransition(classId: 2, to: 1, tagCmd: 1)],
            ),
            IrState(
              id: 1,
              transitions: const [IrTransition(classId: 3, to: 2, tagCmd: 2)],
            ),
            IrState(
              id: 2,
              transitions: const [IrTransition(classId: 4, to: 3, tagCmd: 3)],
            ),
            IrState(
              id: 3,
              acceptRule: 0,
              eofAcceptRule: 0,
              saveMarker: true,
              transitions: const [IrTransition(classId: 5, to: 4, tagCmd: 4)],
            ),
            IrState(
              id: 4,
              eofAcceptRule: 0,
              eofTagCmd: 5,
            ),
          ],
        );
        expectTableMatchesIr(siteEofIr, 'abcd', 0);
        expect(
          interpretScannerIr(siteEofIr, 'abcd', 0),
          equals(
            IrMatch(ruleId: 0, start: 0, end: 2, captures: const [(0, 2)]),
          ),
        );
      },
    );

    test(
      '9. all 5 StartContext dispatches including /iu and unicode: false',
      () {
        ScannerIr buildStartCtxIr({
          required bool unicode,
          required bool iuWord,
        }) => ScannerIr(
          unicode: unicode,
          unicodeIgnoreCaseWordBoundary: iuWord,
          matchPolicy: MatchPolicy.longestMatch,
          alphabet: _buildAlphabet([]),
          registerCount: 0,
          needsMarker: false,
          rules: [
            for (var i = 0; i < 5; i++) IrRule(id: i, name: 'ctx$i'),
          ],
          startStates: const IrStartStates(
            startOfInput: 0,
            afterLineTerminator: 1,
            afterWord: 2,
            afterLeadSurrogate: 3,
            afterNonWord: 4,
          ),
          tagCommands: const [[]],
          states: [
            for (var i = 0; i < 5; i++)
              IrState(id: i, acceptRule: i, eofAcceptRule: i),
          ],
        );

        final iuIr = buildStartCtxIr(unicode: true, iuWord: true);
        for (final (s, pos) in const [
          ('x', 0),
          ('\nx', 1),
          ('\rx', 1),
          ('\r\n', 1),
          ('\u2028x', 1),
          ('\u2029x', 1),
          ('Ax', 1),
          ('0x', 1),
          ('_x', 1),
          ('\u017Fx', 1),
          ('\u212Ax', 1),
          ('\uD800x', 1),
          ('\uD83Dx', 1),
          ('\uDBFFx', 1),
          ('!x', 1),
        ]) {
          expectTableMatchesIr(iuIr, s, pos, sticky: false);
        }

        final uIr = buildStartCtxIr(unicode: true, iuWord: false);
        expectTableMatchesIr(uIr, '\u017Fx', 1, sticky: false);
        expectTableMatchesIr(uIr, '\u212Ax', 1, sticky: false);

        final legacyIr = buildStartCtxIr(unicode: false, iuWord: false);
        expectTableMatchesIr(legacyIr, '\uD83Dx', 1, sticky: false);
      },
    );

    test('10. sticky mid-surrogate step-back + clean regs on fallback', () {
      final alpha = _buildAlphabet([
        (0xD800, 0xDC00, 2), // lead surrogate
        (0xDC00, 0xE000, 3), // trail surrogate
      ]);

      // Step-back succeeds on '😀' at pos=1 -> [0..2].
      final astralIr = ScannerIr(
        unicode: true,
        matchPolicy: MatchPolicy.leftmostFirst,
        alphabet: alpha,
        registerCount: 2,
        needsMarker: false,
        rules: [
          IrRule(
            id: 0,
            name: 'astral',
            captures: const [
              IrCapture(group: 1, name: 'g', startReg: 0, endReg: 1),
            ],
          ),
        ],
        startStates: const IrStartStates.uniform(0),
        tagCommands: const [
          [],
          [IrTagOp.setPos(0)],
          [IrTagOp.setPos(1)],
        ],
        states: [
          IrState(
            id: 0,
            transitions: const [IrTransition(classId: 2, to: 1, tagCmd: 1)],
          ),
          IrState(
            id: 1,
            transitions: const [IrTransition(classId: 3, to: 2)],
          ),
          IrState(
            id: 2,
            acceptRule: 0,
            finalTagCmd: 2,
            eofAcceptRule: 0,
            eofTagCmd: 2,
          ),
        ],
      );
      expectTableMatchesIr(astralIr, '😀', 1, sticky: true);
      expectTableMatchesIr(astralIr, '😀', 1, sticky: false);

      // Step-back FAILS at start-1 AFTER mutating regs[0] -> fallback to start
      // MUST observe reset regs[0] == -1 (optional capture stays null)!
      final failMutateIr = ScannerIr(
        unicode: true,
        matchPolicy: MatchPolicy.leftmostFirst,
        alphabet: alpha,
        registerCount: 2,
        needsMarker: false,
        rules: [
          IrRule(
            id: 0,
            name: 'fallback',
            captures: const [
              IrCapture(group: 1, name: 'opt', startReg: 0, endReg: 1),
            ],
          ),
        ],
        startStates: const IrStartStates(
          startOfInput: 0,
          afterLineTerminator: 0,
          afterWord:
              0, // at 'a😀' pos=1: consumes lead setting r0=1, then dies!
          afterLeadSurrogate:
              2, // at 'a😀' pos=2: accepts [2..2] with untouched r0/r1 = -1!
          afterNonWord: 0,
        ),
        tagCommands: const [
          [],
          [IrTagOp.setPos(0), IrTagOp.setPos(1)],
        ],
        states: [
          IrState(
            id: 0,
            transitions: const [IrTransition(classId: 2, to: 1, tagCmd: 1)],
          ),
          IrState(id: 1), // dead on trail surrogate!
          IrState(id: 2, acceptRule: 0, eofAcceptRule: 0),
        ],
      );
      expectTableMatchesIr(failMutateIr, 'a😀', 2, sticky: true);
      expect(
        interpretScannerIr(failMutateIr, 'a😀', 2),
        equals(IrMatch(ruleId: 0, start: 2, end: 2, captures: const [null])),
      );

      // unicode: false never steps back.
      final legacyAstral = ScannerIr(
        unicode: false,
        matchPolicy: MatchPolicy.leftmostFirst,
        alphabet: alpha,
        registerCount: 2,
        needsMarker: false,
        rules: astralIr.rules,
        startStates: astralIr.startStates,
        tagCommands: astralIr.tagCommands,
        states: astralIr.states,
      );
      expectTableMatchesIr(legacyAstral, '😀', 1, sticky: true);
    });

    test('11. BMP / non-ASCII 2-stage page table boundary code units', () {
      const boundaryUnits = <int>[
        0x007F,
        0x0080,
        0x00BF,
        0x00C0,
        0x2028,
        0x2029,
        0xD800,
        0xDBFF,
        0xDC00,
        0xDFFF,
        0xFFFE,
        0xFFFF,
      ];
      final overrides = <(int, int, int)>[
        for (var i = 0; i < boundaryUnits.length; i++)
          (boundaryUnits[i], boundaryUnits[i] + 1, i + 2),
      ];
      final alpha = _buildAlphabet(overrides);
      final ir = ScannerIr(
        unicode: false,
        matchPolicy: MatchPolicy.longestMatch,
        alphabet: alpha,
        registerCount: 0,
        needsMarker: false,
        rules: [
          for (var i = 0; i < boundaryUnits.length; i++)
            IrRule(id: i, name: 'u$i'),
        ],
        startStates: const IrStartStates.uniform(0),
        tagCommands: const [[]],
        states: [
          IrState(
            id: 0,
            transitions: [
              for (var i = 0; i < boundaryUnits.length; i++)
                IrTransition(classId: i + 2, to: i + 1),
            ],
          ),
          for (var i = 0; i < boundaryUnits.length; i++)
            IrState(id: i + 1, acceptRule: i, eofAcceptRule: i),
        ],
      );

      for (var i = 0; i < boundaryUnits.length; i++) {
        final s = String.fromCharCode(boundaryUnits[i]);
        expectTableMatchesIr(ir, s, 0);
        expect(interpretScannerIr(ir, s, 0)?.ruleId, equals(i));
      }
      expectTableMatchesIr(ir, 'A', 0);
    });

    test('12 & 13. EOF at end, no EOF after dead break, and rowDisplacement stress', () {
      // Classes 1..7 so K = 8; state 1 has majority default (target=1, tagCmd=1)
      // and non-default on class 2 (target=2, tagCmd=2), leaf state 2 has 0 non-defaults,
      // and ec = K - 1 = 7 hits the default path at max(base) + 7 (exercising K-padding!).
      final alpha = _buildAlphabet([
        (0x61, 0x62, 2), // 'a'
        (0x62, 0x63, 3), // 'b'
        (0x63, 0x64, 4), // 'c'
        (0x64, 0x65, 5), // 'd'
        (0x65, 0x66, 6), // 'e'
        (0x66, 0x67, 7), // 'f' (ec = K - 1)
      ]);
      final ir = ScannerIr(
        unicode: true,
        matchPolicy: MatchPolicy.longestMatch,
        alphabet: alpha,
        registerCount: 2,
        needsMarker: false,
        rules: [
          IrRule(
            id: 0,
            name: 'eofOnly',
            captures: const [
              IrCapture(group: 1, name: 'c', startReg: 0, endReg: 1),
            ],
          ),
          IrRule(id: 1, name: 'leaf'),
        ],
        startStates: const IrStartStates.uniform(0),
        tagCommands: const [
          [],
          [IrTagOp.setPos(0)],
          [IrTagOp.setPos(1)],
        ],
        states: [
          IrState(
            id: 0,
            eofAcceptRule: 0,
            eofTagCmd: 0,
            transitions: const [
              IrTransition(classId: 2, to: 1, tagCmd: 2),
              IrTransition(classId: 3, to: 0, tagCmd: 1),
              IrTransition(classId: 4, to: 0, tagCmd: 1),
              IrTransition(classId: 5, to: 0, tagCmd: 1),
              IrTransition(classId: 6, to: 0, tagCmd: 1),
              IrTransition(classId: 7, to: 0, tagCmd: 1),
            ],
          ),
          // 0-non-default leaf state (accepts rule 1, all transitions dead).
          IrState(id: 1, acceptRule: 1, eofAcceptRule: 1),
        ],
      );

      // EOF at startPos == source.length.
      expectTableMatchesIr(ir, '', 0);
      expectTableMatchesIr(ir, 'xyz', 3);
      // Dead arc on 'z' (class 1) from state 0 breaks early: EOF accept MUST NOT fire!
      expectTableMatchesIr(ir, 'z', 0);
      expect(interpretScannerIr(ir, 'z', 0), isNull);
      // Max ec = 7 ('f') uses defaultTag (cmd 1) and loops to state 0, then 'a' uses nextTag (cmd 2) to leaf!
      expectTableMatchesIr(ir, 'fffff', 0);
      expectTableMatchesIr(ir, 'fa', 0);
    });

    test(
      '12. rowDisplacement asymmetric tag-table nullability (defaultTag vs nextTag)',
      () {
        final alpha = _buildAlphabet([
          (0x61, 0x62, 2), // 'a'
          (0x62, 0x63, 3), // 'b'
        ]);
        final asciiCodes = List<int>.filled(128, 1)
          ..[0x61] = 2
          ..[0x62] = 3;
        final asciiEc = Uint16List.fromList(asciiCodes);
        final bmpHigh = Uint16List(1024);
        final bmpLow = Uint16List.fromList(List<int>.filled(64, 1));
        final tagCmdOffsets = Uint16List.fromList(const [0, 0, 1, 2]);
        final tagCmdOps = Uint16List.fromList(const [0, 0, 0, 0, 1, 0]);

        // Case A: defaultTag != null && nextTag == null — models (?<g>ab).
        // State 1 takes non-zero defaultState[1]=2 with defaultTag[1]=1 (r0=0);
        // State 2 takes owned nextState[7]=3 with nextTag == null.
        final irA = ScannerIr(
          unicode: true,
          matchPolicy: MatchPolicy.longestMatch,
          alphabet: alpha,
          registerCount: 2,
          needsMarker: false,
          rules: [
            IrRule(
              id: 0,
              name: 'ab',
              captures: const [
                IrCapture(group: 1, name: 'g', startReg: 0, endReg: 1),
              ],
            ),
          ],
          startStates: const IrStartStates.uniform(0),
          tagCommands: const [
            [],
            [IrTagOp.setPos(0)],
            [IrTagOp.setPos(1)],
          ],
          states: [
            IrState(
              id: 0,
              transitions: const [IrTransition(classId: 2, to: 1, tagCmd: 1)],
            ),
            IrState(
              id: 1,
              transitions: const [IrTransition(classId: 3, to: 2)],
            ),
            IrState(
              id: 2,
              acceptRule: 0,
              finalTagCmd: 2,
              eofAcceptRule: 0,
              eofTagCmd: 2,
            ),
          ],
        )..validate();

        final tableA = ScannerTable.rowDisplacement(
          asciiEc: asciiEc,
          bmpHigh: bmpHigh,
          bmpLow: bmpLow,
          classCount: 4,
          startOfInput: 1,
          afterLineTerminator: 1,
          afterWord: 1,
          afterLeadSurrogate: 1,
          afterNonWord: 1,
          unicode: true,
          needsMarker: false,
          isLongestMatch: true,
          registerCount: 2,
          maxSpecial: 0,
          stateAcceptRule: Uint16List.fromList(const [0, 0, 0, 1]),
          stateAcceptTag: Uint16List.fromList(const [0, 0, 0, 2]),
          stateEofAcceptRule: Uint16List.fromList(const [0, 0, 0, 1]),
          stateEofAcceptTag: Uint16List.fromList(const [0, 0, 0, 2]),
          base: Uint16List.fromList(const [0, 0, 4, 4]),
          check: Uint16List.fromList(
            const [0xFFFF, 1, 0xFFFF, 1, 0xFFFF, 0xFFFF, 0xFFFF, 2],
          ),
          nextState: Uint16List.fromList(const [0, 0, 0, 0, 0, 0, 0, 3]),
          defaultState: Uint16List.fromList(const [0, 2, 0, 0]),
          defaultTag: Uint16List.fromList(const [0, 1, 0, 0]),
          nextTag: null,
          tagCmdOffsets: tagCmdOffsets,
          tagCmdOps: tagCmdOps,
        );
        validateScannerTable(tableA);

        // Case B: defaultTag == null && nextTag != null — models a(?<g>b).
        // State 1 takes non-zero defaultState[1]=2 with defaultTag == null;
        // State 2 takes owned nextState[7]=3 with nextTag[7]=1 (r0=1).
        final irB = ScannerIr(
          unicode: true,
          matchPolicy: MatchPolicy.longestMatch,
          alphabet: alpha,
          registerCount: 2,
          needsMarker: false,
          rules: [
            IrRule(
              id: 0,
              name: 'aCapB',
              captures: const [
                IrCapture(group: 1, name: 'g', startReg: 0, endReg: 1),
              ],
            ),
          ],
          startStates: const IrStartStates.uniform(0),
          tagCommands: const [
            [],
            [IrTagOp.setPos(0)],
            [IrTagOp.setPos(1)],
          ],
          states: [
            IrState(
              id: 0,
              transitions: const [IrTransition(classId: 2, to: 1)],
            ),
            IrState(
              id: 1,
              transitions: const [IrTransition(classId: 3, to: 2, tagCmd: 1)],
            ),
            IrState(
              id: 2,
              acceptRule: 0,
              finalTagCmd: 2,
              eofAcceptRule: 0,
              eofTagCmd: 2,
            ),
          ],
        )..validate();

        final tableB = ScannerTable.rowDisplacement(
          asciiEc: asciiEc,
          bmpHigh: bmpHigh,
          bmpLow: bmpLow,
          classCount: 4,
          startOfInput: 1,
          afterLineTerminator: 1,
          afterWord: 1,
          afterLeadSurrogate: 1,
          afterNonWord: 1,
          unicode: true,
          needsMarker: false,
          isLongestMatch: true,
          registerCount: 2,
          maxSpecial: 0,
          stateAcceptRule: Uint16List.fromList(const [0, 0, 0, 1]),
          stateAcceptTag: Uint16List.fromList(const [0, 0, 0, 2]),
          stateEofAcceptRule: Uint16List.fromList(const [0, 0, 0, 1]),
          stateEofAcceptTag: Uint16List.fromList(const [0, 0, 0, 2]),
          base: Uint16List.fromList(const [0, 0, 4, 4]),
          check: Uint16List.fromList(
            const [0xFFFF, 1, 0xFFFF, 1, 0xFFFF, 0xFFFF, 0xFFFF, 2],
          ),
          nextState: Uint16List.fromList(const [0, 0, 0, 0, 0, 0, 0, 3]),
          defaultState: Uint16List.fromList(const [0, 2, 0, 0]),
          defaultTag: null,
          nextTag: Uint16List.fromList(const [0, 0, 0, 0, 0, 0, 0, 1]),
          tagCmdOffsets: tagCmdOffsets,
          tagCmdOps: tagCmdOps,
        );
        validateScannerTable(tableB);

        for (final (label, ir, table) in [
          ('defaultTag!=null,nextTag==null', irA, tableA),
          ('defaultTag==null,nextTag!=null', irB, tableB),
        ]) {
          final regs = createTableRegisters(table);
          final out = createTableMatchOut();
          for (final input in const ['ab', 'abx', 'ax', 'b', '']) {
            final expected = interpretScannerIr(ir, input, 0);
            final ruleId = runTableMatchAt(table, input, 0, regs, out);
            if (expected == null) {
              expect(ruleId, equals(-1), reason: '$label on "$input"');
            } else {
              expect(
                ruleId,
                equals(expected.ruleId),
                reason: '$label on "$input"',
              );
              expect(
                out[0],
                equals(expected.start),
                reason: '$label on "$input"',
              );
              expect(
                out[1],
                equals(expected.end),
                reason: '$label on "$input"',
              );
              final cap = expected.captures.single!;
              expect(
                (regs![0], regs[1]),
                equals(cap),
                reason: '$label on "$input"',
              );
            }
          }
        }
      },
    );
  });

  group('validateScannerTable and input validation negative tests', () {
    Uint16List u16(List<int> xs) => Uint16List.fromList(xs);

    ScannerTable validEq({
      Uint16List? asciiEc,
      Uint16List? bmpHigh,
      Uint16List? bmpLow,
      int classCount = 2,
      int strideShift = 1,
      int startOfInput = 2,
      bool unicode = true,
      bool unicodeIgnoreCaseWordBoundary = false,
      bool needsMarker = false,
      int registerCount = 1,
      int maxSpecial = 0,
      Uint16List? stateAcceptRule,
      Uint16List? stateAcceptTag,
      Uint16List? stateEofAcceptRule,
      Uint16List? stateEofAcceptTag,
      Uint16List? trans,
      Uint16List? transTag,
      Uint16List? transLookaheadRule,
      Uint16List? transLookaheadTag,
      Uint16List? tagCmdOffsets,
      Uint16List? tagCmdOps,
      Uint16List? ruleMatchEndReg,
    }) => ScannerTable.equivalenceStride(
      asciiEc: asciiEc ?? u16(List<int>.filled(128, 1)),
      bmpHigh: bmpHigh ?? Uint16List(1024),
      bmpLow: bmpLow ?? u16(List<int>.filled(64, 1)),
      classCount: classCount,
      strideShift: strideShift,
      startOfInput: startOfInput,
      afterLineTerminator: startOfInput,
      afterWord: startOfInput,
      afterLeadSurrogate: startOfInput,
      afterNonWord: startOfInput,
      unicode: unicode,
      unicodeIgnoreCaseWordBoundary: unicodeIgnoreCaseWordBoundary,
      needsMarker: needsMarker,
      isLongestMatch: true,
      registerCount: registerCount,
      maxSpecial: maxSpecial,
      stateAcceptRule: stateAcceptRule ?? u16(const [0, 1]),
      stateAcceptTag: stateAcceptTag,
      stateEofAcceptRule: stateEofAcceptRule ?? u16(const [0, 1]),
      stateEofAcceptTag: stateEofAcceptTag,
      trans: trans ?? u16(const [0, 0, 0, 2]),
      transTag: transTag,
      transLookaheadRule: transLookaheadRule,
      transLookaheadTag: transLookaheadTag,
      tagCmdOffsets: tagCmdOffsets,
      tagCmdOps: tagCmdOps,
      ruleMatchEndReg: ruleMatchEndReg,
    );

    ScannerTable validRd({
      int classCount = 2,
      int startOfInput = 1,
      bool needsMarker = false,
      int maxSpecial = 0,
      Uint16List? stateAcceptRule,
      Uint16List? stateAcceptTag,
      Uint16List? stateEofAcceptRule,
      Uint16List? stateEofAcceptTag,
      Uint16List? base,
      Uint16List? check,
      Uint16List? nextState,
      Uint16List? defaultState,
      Uint16List? defaultTag,
      Uint16List? nextTag,
      Uint16List? nextLookaheadRule,
      Uint16List? nextLookaheadTag,
      Uint16List? tagCmdOffsets,
      Uint16List? tagCmdOps,
      Uint16List? ruleMatchEndReg,
    }) => ScannerTable.rowDisplacement(
      asciiEc: u16(List<int>.filled(128, 1)),
      bmpHigh: Uint16List(1024),
      bmpLow: u16(List<int>.filled(64, 1)),
      classCount: classCount,
      startOfInput: startOfInput,
      afterLineTerminator: startOfInput,
      afterWord: startOfInput,
      afterLeadSurrogate: startOfInput,
      afterNonWord: startOfInput,
      unicode: true,
      needsMarker: needsMarker,
      isLongestMatch: true,
      registerCount: 1,
      maxSpecial: maxSpecial,
      stateAcceptRule: stateAcceptRule ?? u16(const [0, 1]),
      stateAcceptTag: stateAcceptTag,
      stateEofAcceptRule: stateEofAcceptRule ?? u16(const [0, 1]),
      stateEofAcceptTag: stateEofAcceptTag,
      base: base ?? u16(const [0, 0]),
      check: check ?? u16(const [0xFFFF, 1]),
      nextState: nextState ?? u16(const [0, 1]),
      defaultState: defaultState ?? u16(const [0, 0]),
      defaultTag: defaultTag,
      nextTag: nextTag,
      nextLookaheadRule: nextLookaheadRule,
      nextLookaheadTag: nextLookaheadTag,
      tagCmdOffsets: tagCmdOffsets,
      tagCmdOps: tagCmdOps,
      ruleMatchEndReg: ruleMatchEndReg,
    );

    test(
      'encodeScannerTable / decodeScannerTable round-trip full 16-bit 0x0000..0xFFFF and reject invalid inputs',
      () {
        validateScannerTable(validEq());
        validateScannerTable(validRd());

        final values = <int>[
          0x0000,
          0x0001,
          0x7FFF,
          0x8000,
          0xD800,
          0xDFFF,
          0xFFFE,
          0xFFFF,
        ];
        expect(decodeScannerTable(encodeScannerTable(values)), equals(values));
        expect(
          decodeScannerTable(encodeScannerTable(u16(values))),
          equals(values),
        );
        expect(decodeScannerTable(''), isEmpty);
        expect(encodeScannerTable(const <int>[]), equals(''));
        expect(() => decodeScannerTable('AA=='), throwsArgumentError);
        expect(() => decodeScannerTable('!@#'), throwsFormatException);
        expect(() => encodeScannerTable(const [-1]), throwsRangeError);
        expect(() => encodeScannerTable(const [0x10000]), throwsRangeError);

        for (final bad in const [0x8000, 0xD800, 0xDFFF, 0xFFFF]) {
          expect(
            () => validateScannerTable(
              validEq(
                asciiEc: u16([bad, ...List<int>.filled(127, 1)]),
              ),
            ),
            throwsArgumentError,
          );
          expect(
            () => validateScannerTable(validEq(trans: u16([0, 0, 0, bad]))),
            throwsArgumentError,
          );
          if (bad != 0xFFFF) {
            expect(
              () => validateScannerTable(validRd(check: u16([0xFFFF, bad]))),
              throwsArgumentError,
            );
          }
          expect(
            () => validateScannerTable(validEq(ruleMatchEndReg: u16([bad]))),
            throwsArgumentError,
          );
        }
      },
    );

    test(
      'rejects invalid classifier, alignment, K-padding, tags, and ruleMatchEndReg',
      () {
        // !unicode && unicodeIgnoreCaseWordBoundary
        expect(
          () => validateScannerTable(
            validEq(unicode: false, unicodeIgnoreCaseWordBoundary: true),
          ),
          throwsArgumentError,
        );
        // Bad classifier lengths / blocks / ec=0
        expect(
          () => validateScannerTable(validEq(asciiEc: u16(const [1]))),
          throwsArgumentError,
        );
        expect(
          () => validateScannerTable(validEq(bmpHigh: u16(const [0]))),
          throwsArgumentError,
        );
        expect(
          () => validateScannerTable(validEq(bmpLow: u16(const [1]))),
          throwsArgumentError,
        );
        expect(
          () => validateScannerTable(
            validEq(
              bmpHigh: u16([1, ...List<int>.filled(1023, 0)]),
            ),
          ),
          throwsArgumentError,
        );
        expect(
          () => validateScannerTable(
            validEq(
              asciiEc: u16([0, ...List<int>.filled(127, 1)]),
            ),
          ),
          throwsArgumentError,
        );
        // Unaligned equivalenceStride start state, maxSpecial, or trans target
        expect(
          () => validateScannerTable(validEq(startOfInput: 1)),
          throwsArgumentError,
        );
        expect(
          () => validateScannerTable(validEq(maxSpecial: 1)),
          throwsArgumentError,
        );
        expect(
          () => validateScannerTable(validEq(trans: u16(const [0, 0, 0, 1]))),
          throwsArgumentError,
        );
        // Missing K-padding in rowDisplacement (maxBase=1, classCount=2 requires len >= 3)
        expect(
          () => validateScannerTable(
            validRd(
              base: u16(const [0, 1]),
              check: u16(const [0xFFFF, 0xFFFF]),
              nextState: u16(const [0, 0]),
            ),
          ),
          throwsArgumentError,
        );
        // Invalid check owner 0 in rowDisplacement
        expect(
          () => validateScannerTable(validRd(check: u16(const [0, 1]))),
          throwsArgumentError,
        );
        // Tag bytecode errors: mismatched nullability, bad offsets, bad opKind, reg OOB
        expect(
          () => validateScannerTable(validEq(tagCmdOffsets: u16(const [0, 0]))),
          throwsArgumentError,
        );
        expect(
          () =>
              validateScannerTable(validEq(stateAcceptTag: u16(const [0, 0]))),
          throwsArgumentError,
        );
        expect(
          () => validateScannerTable(
            validEq(
              tagCmdOffsets: u16(const [0, 1]),
              tagCmdOps: u16(const [0, 0, 0]),
            ),
          ),
          throwsArgumentError,
        );
        expect(
          () => validateScannerTable(
            validEq(
              tagCmdOffsets: u16(const [0, 0, 1]),
              tagCmdOps: u16(const [3, 0, 0]), // invalid opKind 3
            ),
          ),
          throwsArgumentError,
        );
        expect(
          () => validateScannerTable(
            validEq(
              registerCount: 1,
              tagCmdOffsets: u16(const [0, 0, 1]),
              tagCmdOps: u16(const [0, 1, 0]), // dst=1 >= registerCount=1
            ),
          ),
          throwsArgumentError,
        );
        expect(
          () => validateScannerTable(
            validEq(
              tagCmdOffsets: u16(const [0, 0, 1]),
              tagCmdOps: u16(const [0, 0, 0]),
              transLookaheadTag: u16(const [0, 0, 0, 1]),
            ),
          ),
          throwsArgumentError,
        );
        // ruleMatchEndReg out of bounds or ruleId exceeding ruleMatchEndReg.length
        expect(
          () => validateScannerTable(
            validEq(registerCount: 1, ruleMatchEndReg: u16(const [1])),
          ),
          throwsArgumentError,
        );
        expect(
          () => validateScannerTable(
            validEq(
              stateAcceptRule: u16(const [0, 2]),
              stateEofAcceptRule: u16(const [0, 2]),
              ruleMatchEndReg: u16(
                const [0],
              ), // length 1, active reg 0, but ruleId=1!
            ),
          ),
          throwsA(
            isA<ArgumentError>().having(
              (e) => e.message.toString(),
              'message',
              contains('ruleMatchEndReg.length'),
            ),
          ),
        );
      },
    );

    test(
      'enforces ScannerIr structural invariants (marker, accept/EOF, tags, ruleMatchEndReg, 16-bit overflow)',
      () {
        final tagOffsets = u16(const [0, 0, 1]);
        final tagOps = u16(const [0, 0, 0]); // cmd 1 = setPos(0)

        Matcher argErrorContaining(String substring) => throwsA(
          isA<ArgumentError>().having(
            (e) => e.message.toString(),
            'message',
            contains(substring),
          ),
        );

        // Positive sanity: valid special state with needsMarker: true passes both layouts.
        validateScannerTable(validEq(needsMarker: true, maxSpecial: 2));
        validateScannerTable(validRd(needsMarker: true, maxSpecial: 1));

        // (a) maxSpecial > 0 requires needsMarker == true (both layouts).
        expect(
          () => validateScannerTable(
            validEq(needsMarker: false, maxSpecial: 2),
          ),
          argErrorContaining('needsMarker'),
        );
        expect(
          () => validateScannerTable(
            validRd(needsMarker: false, maxSpecial: 1),
          ),
          argErrorContaining('needsMarker'),
        );

        // (b) Special (saveMarker) state 1..maxSpecialIndex MUST be accepting.
        expect(
          () => validateScannerTable(
            validEq(
              needsMarker: true,
              maxSpecial: 2,
              stateAcceptRule: u16(const [0, 0]),
              stateEofAcceptRule: u16(const [0, 0]),
            ),
          ),
          argErrorContaining('Special (saveMarker) state 1'),
        );
        expect(
          () => validateScannerTable(
            validRd(
              needsMarker: true,
              maxSpecial: 1,
              stateAcceptRule: u16(const [0, 0]),
              stateEofAcceptRule: u16(const [0, 0]),
            ),
          ),
          argErrorContaining('Special (saveMarker) state 1'),
        );

        // (c) stateAcceptRule[i] != 0 requires matching stateEofAcceptRule & stateEofAcceptTag.
        expect(
          () => validateScannerTable(
            validEq(
              stateAcceptRule: u16(const [0, 1]),
              stateEofAcceptRule: u16(const [0, 0]),
            ),
          ),
          argErrorContaining('stateEofAcceptRule'),
        );
        expect(
          () => validateScannerTable(
            validEq(
              stateAcceptRule: u16(const [0, 1]),
              stateEofAcceptRule: u16(const [0, 2]),
            ),
          ),
          argErrorContaining('stateEofAcceptRule'),
        );
        expect(
          () => validateScannerTable(
            validEq(
              tagCmdOffsets: tagOffsets,
              tagCmdOps: tagOps,
              stateAcceptTag: u16(const [0, 1]),
              stateEofAcceptTag: u16(const [0, 0]),
            ),
          ),
          argErrorContaining('stateEofAcceptTag'),
        );
        expect(
          () => validateScannerTable(
            validRd(
              tagCmdOffsets: tagOffsets,
              tagCmdOps: tagOps,
              stateAcceptTag: u16(const [0, 1]),
              stateEofAcceptTag: null,
            ),
          ),
          argErrorContaining('stateEofAcceptTag'),
        );

        // (d) Simultaneous stateAcceptRule[i] != 0 and outgoing lookahead rule.
        expect(
          () => validateScannerTable(
            validEq(
              stateAcceptRule: u16(const [0, 1]),
              stateEofAcceptRule: u16(const [0, 1]),
              transLookaheadRule: u16(const [0, 0, 0, 1]),
            ),
          ),
          argErrorContaining('transLookaheadRule'),
        );
        expect(
          () => validateScannerTable(
            validRd(
              stateAcceptRule: u16(const [0, 1]),
              stateEofAcceptRule: u16(const [0, 1]),
              nextLookaheadRule: u16(const [0, 1]),
            ),
          ),
          argErrorContaining('nextLookaheadRule'),
        );

        // (e) Non-zero tag or target on dead / non-accepting slots.
        // Dead state 0 accept/eof tags & defaultState[0]/defaultTag[0] & eq dead row 0.
        expect(
          () => validateScannerTable(
            validEq(
              tagCmdOffsets: tagOffsets,
              tagCmdOps: tagOps,
              stateAcceptTag: u16(const [1, 1]),
              stateEofAcceptTag: u16(const [0, 1]),
            ),
          ),
          argErrorContaining('stateAcceptTag[0]'),
        );
        expect(
          () => validateScannerTable(
            validEq(
              tagCmdOffsets: tagOffsets,
              tagCmdOps: tagOps,
              stateAcceptTag: u16(const [0, 1]),
              stateEofAcceptTag: u16(const [1, 1]),
            ),
          ),
          argErrorContaining('stateEofAcceptTag[0]'),
        );
        expect(
          () => validateScannerTable(
            validRd(defaultState: u16(const [1, 0])),
          ),
          argErrorContaining('defaultState[0]'),
        );
        expect(
          () => validateScannerTable(
            validRd(
              tagCmdOffsets: tagOffsets,
              tagCmdOps: tagOps,
              defaultTag: u16(const [1, 0]),
            ),
          ),
          argErrorContaining('defaultTag[0]'),
        );
        expect(
          () => validateScannerTable(
            validEq(trans: u16(const [0, 2, 0, 2])),
          ),
          argErrorContaining('Dead state row trans[1]'),
        );
        expect(
          () => validateScannerTable(
            validEq(
              tagCmdOffsets: tagOffsets,
              tagCmdOps: tagOps,
              transTag: u16(const [0, 1, 0, 0]),
            ),
          ),
          argErrorContaining('Dead state row transTag[1]'),
        );
        expect(
          () => validateScannerTable(
            validEq(
              transLookaheadRule: u16(const [0, 1, 0, 0]),
            ),
          ),
          argErrorContaining('Dead state row transLookaheadRule[1]'),
        );
        expect(
          () => validateScannerTable(
            validEq(
              tagCmdOffsets: tagOffsets,
              tagCmdOps: tagOps,
              transLookaheadRule: u16(const [0, 0, 0, 0]),
              transLookaheadTag: u16(const [0, 1, 0, 0]),
            ),
          ),
          argErrorContaining('Dead state row transLookaheadTag[1]'),
        );
        // Non-accepting live state 1 with non-zero accept/eof tag.
        expect(
          () => validateScannerTable(
            validEq(
              stateAcceptRule: u16(const [0, 0]),
              stateEofAcceptRule: u16(const [0, 0]),
              tagCmdOffsets: tagOffsets,
              tagCmdOps: tagOps,
              stateAcceptTag: u16(const [0, 1]),
            ),
          ),
          argErrorContaining('stateAcceptTag[1]'),
        );
        expect(
          () => validateScannerTable(
            validEq(
              stateAcceptRule: u16(const [0, 0]),
              stateEofAcceptRule: u16(const [0, 0]),
              tagCmdOffsets: tagOffsets,
              tagCmdOps: tagOps,
              stateEofAcceptTag: u16(const [0, 1]),
            ),
          ),
          argErrorContaining('stateEofAcceptTag[1]'),
        );
        // Dead transition with non-zero tag (equivalenceStride trans, rowDisplacement default & owned next).
        expect(
          () => validateScannerTable(
            validEq(
              tagCmdOffsets: tagOffsets,
              tagCmdOps: tagOps,
              trans: u16(const [0, 0, 0, 0]),
              transTag: u16(const [0, 0, 0, 1]),
            ),
          ),
          argErrorContaining('transTag[3]'),
        );
        expect(
          () => validateScannerTable(
            validRd(
              tagCmdOffsets: tagOffsets,
              tagCmdOps: tagOps,
              defaultState: u16(const [0, 0]),
              defaultTag: u16(const [0, 1]),
            ),
          ),
          argErrorContaining('defaultTag[1]'),
        );
        expect(
          () => validateScannerTable(
            validRd(
              tagCmdOffsets: tagOffsets,
              tagCmdOps: tagOps,
              check: u16(const [0xFFFF, 1]),
              nextState: u16(const [0, 0]),
              nextTag: u16(const [0, 1]),
            ),
          ),
          argErrorContaining('nextTag[1]'),
        );
        // Zero lookahead rule with non-zero lookahead tag (both layouts).
        expect(
          () => validateScannerTable(
            validEq(
              stateAcceptRule: u16(const [0, 0]),
              stateEofAcceptRule: u16(const [0, 0]),
              tagCmdOffsets: tagOffsets,
              tagCmdOps: tagOps,
              transLookaheadRule: u16(const [0, 0, 0, 0]),
              transLookaheadTag: u16(const [0, 0, 0, 1]),
            ),
          ),
          argErrorContaining('transLookaheadTag[3]'),
        );
        expect(
          () => validateScannerTable(
            validRd(
              stateAcceptRule: u16(const [0, 0]),
              stateEofAcceptRule: u16(const [0, 0]),
              tagCmdOffsets: tagOffsets,
              tagCmdOps: tagOps,
              nextLookaheadRule: u16(const [0, 0]),
              nextLookaheadTag: u16(const [0, 1]),
            ),
          ),
          argErrorContaining('nextLookaheadTag[1]'),
        );

        // (f) Empty or all-0xFFFF ruleMatchEndReg MUST be rejected (callers pass null).
        expect(
          () => validateScannerTable(validEq(ruleMatchEndReg: Uint16List(0))),
          argErrorContaining('null instead of empty'),
        );
        expect(
          () => validateScannerTable(validEq(ruleMatchEndReg: u16([0xFFFF]))),
          argErrorContaining('all entries are 0xFFFF'),
        );
        expect(
          () => validateScannerTable(
            validRd(ruleMatchEndReg: u16([0xFFFF, 0xFFFF])),
          ),
          argErrorContaining('all entries are 0xFFFF'),
        );

        // (g) 16-bit state-count overflow (rowDisplacement stateCount >= 0xFFFF;
        //     equivalenceStride (stateCount << strideShift) > 0xFFFF).
        final rdZeros = Uint16List(0x10000);
        expect(
          () => validateScannerTable(
            validRd(
              stateAcceptRule: rdZeros,
              stateEofAcceptRule: rdZeros,
              base: rdZeros,
              defaultState: rdZeros,
            ),
          ),
          argErrorContaining('rowDisplacement stateCount'),
        );
        final eqStates = Uint16List(0x8001);
        final eqTrans = Uint16List(0x8001 * 2);
        expect(
          () => validateScannerTable(
            validEq(
              strideShift: 1,
              stateAcceptRule: eqStates,
              stateEofAcceptRule: eqStates,
              trans: eqTrans,
            ),
          ),
          argErrorContaining('exceeds 16-bit limit'),
        );
      },
    );

    test(
      'runTableMatch / runTableMatchAt validate startPos, regs, and matchOut',
      () {
        final table = validEq(registerCount: 2);
        final regs = createTableRegisters(table);
        final out = createTableMatchOut();

        expect(
          () => runTableMatch(table, 'abc', -1, regs, out),
          throwsRangeError,
        );
        expect(
          () => runTableMatch(table, 'abc', 4, regs, out),
          throwsRangeError,
        );
        expect(
          () => runTableMatchAt(table, 'abc', -1, regs, out),
          throwsRangeError,
        );
        expect(
          () => runTableMatchAt(table, 'abc', 0, null, out),
          throwsArgumentError,
        );
        expect(
          () => runTableMatchAt(table, 'abc', 0, Int32List(1), out),
          throwsArgumentError,
        );
        expect(
          () => runTableMatchAt(table, 'abc', 0, regs, Int32List(1)),
          throwsArgumentError,
        );
      },
    );
  });
}
