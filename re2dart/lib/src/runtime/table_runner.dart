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
import 'dart:typed_data';

final Uint16List _emptyUint16 = Uint16List(0);

/// Decodes a little-endian Base64-encoded 16-bit table into a [Uint16List].
///
/// Throws [FormatException] if [base64Data] is not valid Base64, or throws if
/// the decoded byte length is odd.
Uint16List decodeScannerTable(String base64Data) {
  if (base64Data.isEmpty) {
    return Uint16List(0);
  }
  final bytes = base64Decode(base64Data);
  if (bytes.lengthInBytes.isOdd) {
    throw ArgumentError.value(
      base64Data.length,
      'base64Data',
      'Decoded byte length (${bytes.lengthInBytes}) must be even.',
    );
  }
  final out = Uint16List(bytes.lengthInBytes >> 1);
  for (var i = 0, j = 0; j < out.length; i += 2, j++) {
    out[j] = bytes[i] | (bytes[i + 1] << 8);
  }
  return out;
}

/// Encodes unsigned 16-bit values (`0x0000..0xFFFF`) as little-endian Base64.
///
/// Throws if any element of [values] is outside `0..0xFFFF`.
String encodeScannerTable(List<int> values) {
  if (values.isEmpty) {
    return '';
  }
  final bytes = Uint8List(values.length << 1);
  for (var i = 0, j = 0; i < values.length; i++, j += 2) {
    final v = values[i];
    if (v < 0 || v > ScannerTable.maxTableValue) {
      throw RangeError.range(v, 0, ScannerTable.maxTableValue, 'values[$i]');
    }
    bytes[j] = v & 0xFF;
    bytes[j + 1] = v >>> 8;
  }
  return base64Encode(bytes);
}

/// Transition table consumed by [runTableMatch] and [runTableMatchAt].
///
/// Every cell stored in any [Uint16List] table field is an unsigned 16-bit
/// integer (`0x0000..0xFFFF`).
final class ScannerTable {
  /// Constructs a power-of-two equivalence-stride table (`isRowDisplacement == false`).
  ///
  /// Start states, [maxSpecial], and [trans] targets are pre-shifted by
  /// [strideShift] (`stateIdx << strideShift`, with `0` = dead).
  ScannerTable.equivalenceStride({
    required this.asciiEc,
    required this.bmpHigh,
    required this.bmpLow,
    required this.classCount,
    required this.strideShift,
    required this.startOfInput,
    required this.afterLineTerminator,
    required this.afterWord,
    int? afterUnicodeIgnoreCaseWord,
    required this.afterLeadSurrogate,
    required this.afterNonWord,
    required this.unicode,
    this.unicodeIgnoreCaseWordBoundary = false,
    required this.needsMarker,
    required this.isLongestMatch,
    required this.registerCount,
    required this.maxSpecial,
    required this.stateAcceptRule,
    this.stateAcceptTag,
    required this.stateEofAcceptRule,
    this.stateEofAcceptTag,
    required this.trans,
    this.transTag,
    this.transLookaheadRule,
    this.transLookaheadTag,
    this.tagCmdOffsets,
    this.tagCmdOps,
    this.ruleMatchEndReg,
  }) : afterUnicodeIgnoreCaseWord = afterUnicodeIgnoreCaseWord ?? afterWord,
       isRowDisplacement = false,
       base = _emptyUint16,
       check = _emptyUint16,
       nextState = _emptyUint16,
       defaultState = _emptyUint16,
       defaultTag = null,
       nextTag = null,
       nextLookaheadRule = null,
       nextLookaheadTag = null;

  /// Constructs a Tarjan-Yao row-displacement table (`isRowDisplacement == true`).
  ///
  /// Start states, [maxSpecial], [nextState], and [defaultState] store
  /// unshifted state indices (`0` = dead, `1..maxSpecial` = `saveMarker`
  /// states, `maxSpecial+1..stateCount` = remaining states).
  ScannerTable.rowDisplacement({
    required this.asciiEc,
    required this.bmpHigh,
    required this.bmpLow,
    required this.classCount,
    required this.startOfInput,
    required this.afterLineTerminator,
    required this.afterWord,
    int? afterUnicodeIgnoreCaseWord,
    required this.afterLeadSurrogate,
    required this.afterNonWord,
    required this.unicode,
    this.unicodeIgnoreCaseWordBoundary = false,
    required this.needsMarker,
    required this.isLongestMatch,
    required this.registerCount,
    required this.maxSpecial,
    required this.stateAcceptRule,
    this.stateAcceptTag,
    required this.stateEofAcceptRule,
    this.stateEofAcceptTag,
    required this.base,
    required this.check,
    required this.nextState,
    required this.defaultState,
    this.defaultTag,
    this.nextTag,
    this.nextLookaheadRule,
    this.nextLookaheadTag,
    this.tagCmdOffsets,
    this.tagCmdOps,
    this.ruleMatchEndReg,
  }) : afterUnicodeIgnoreCaseWord = afterUnicodeIgnoreCaseWord ?? afterWord,
       isRowDisplacement = true,
       strideShift = 0,
       trans = _emptyUint16,
       transTag = null,
       transLookaheadRule = null,
       transLookaheadTag = null;

  /// Sentinel value (`0xFFFF`) for unoccupied [check] slots and rules without
  /// trailing lookahead in [ruleMatchEndReg].
  static const int sentinel = 0xFFFF;

  /// Maximum unsigned 16-bit value (`0xFFFF`) in any table cell.
  static const int maxTableValue = 0xFFFF;

  /// Tag bytecode op: `regs[dst] = pos`.
  static const int opSetPos = 0;

  /// Tag bytecode op: `regs[dst] = -1`.
  static const int opSetNeg = 1;

  /// Tag bytecode op: `regs[dst] = regs[src]`.
  static const int opCopy = 2;

  // --- Character equivalence-class classifier ---

  /// 128-unit lookup table mapping ASCII `0x00..0x7F` to equivalence class IDs.
  final Uint16List asciiEc;

  /// 1024-unit high-page index (`c >> 6`) into 64-unit blocks of [bmpLow].
  final Uint16List bmpHigh;

  /// Deduplicated 64-unit UTF-16 blocks mapping non-ASCII code units to class IDs.
  final Uint16List bmpLow;

  /// Total equivalence class count including `eofClass == 0` (`>= 2`).
  final int classCount;

  // --- Layout discriminator ---

  /// `false` for equivalence-stride tables, `true` for row-displacement tables.
  final bool isRowDisplacement;

  /// Power-of-two shift for equivalence-stride layout (`0` for row-displacement).
  final int strideShift;

  // --- Lookbehind start states ---

  final int startOfInput;
  final int afterLineTerminator;
  final int afterWord;
  final int afterUnicodeIgnoreCaseWord;
  final int afterLeadSurrogate;
  final int afterNonWord;

  // --- Scanner configuration flags & counts ---

  final bool unicode;
  final bool unicodeIgnoreCaseWordBoundary;
  final bool needsMarker;
  final bool isLongestMatch;
  final int registerCount;

  /// Pre-shifted `maxSpecialIndex << strideShift` for equivalence-stride, or
  /// unshifted `maxSpecialIndex` for row-displacement.
  final int maxSpecial;

  // --- Per-state acceptance tables (length `stateCount + 1`) ---

  /// `0` = non-accepting, else `ruleId + 1`.
  final Uint16List stateAcceptRule;

  /// Optional tag-command ID per state (`null` if scanner has no tags).
  final Uint16List? stateAcceptTag;

  /// `0` = no EOF accept, else `ruleId + 1`.
  final Uint16List stateEofAcceptRule;

  /// Optional EOF tag-command ID per state (`null` if scanner has no tags).
  final Uint16List? stateEofAcceptTag;

  // --- Equivalence-stride transition tables ---

  final Uint16List trans;
  final Uint16List? transTag;
  final Uint16List? transLookaheadRule;
  final Uint16List? transLookaheadTag;

  // --- Row-displacement transition tables ---

  final Uint16List base;
  final Uint16List check;
  final Uint16List nextState;
  final Uint16List defaultState;
  final Uint16List? defaultTag;
  final Uint16List? nextTag;
  final Uint16List? nextLookaheadRule;
  final Uint16List? nextLookaheadTag;

  // --- Tag command bytecode ---

  /// Length `cmdCount + 1`, storing 3-unit op indices into [tagCmdOps].
  final Uint16List? tagCmdOffsets;

  /// Flat 3-unit-per-op bytecode `[opKind, dst, src]`.
  final Uint16List? tagCmdOps;

  // --- Trailing lookahead effective-end registers ---

  /// Optional table of length `ruleCount`; [sentinel] (`0xFFFF`) = none, else
  /// `matchEndReg`.
  ///
  /// Must be `null` when no rule uses trailing lookahead: any non-null table
  /// must be non-empty and contain at least one element `!= sentinel`.
  final Uint16List? ruleMatchEndReg;
}

/// Allocates a reusable tag-register buffer for [table], or `null` if
/// [ScannerTable.registerCount] is `0`.
Int32List? createTableRegisters(ScannerTable table) =>
    table.registerCount > 0 ? Int32List(table.registerCount) : null;

/// Allocates a reusable 2-element `[matchStart, matchEnd]` output buffer for
/// [runTableMatch] and [runTableMatchAt].
Int32List createTableMatchOut() => Int32List(2);

/// Executes [table] against [source] starting at UTF-16 offset [startPos] with
/// sticky `RegExp.matchAsPrefix` semantics.
///
/// When [ScannerTable.unicode] is `true` and [startPos] lies between a lead
/// (`0xD800..0xDBFF`) and trail (`0xDC00..0xDFFF`) surrogate, implements
/// `OptionallyStepBackToLeadSurrogate` (trying `startPos - 1` first and falling
/// back to `startPos` if unmatched).
///
/// Writes `[matchStart, matchEnd]` into [matchOut] and returns the winning
/// 0-based `ruleId`, or `-1` on no match.
int runTableMatch(
  ScannerTable table,
  String source,
  int startPos,
  Int32List? regs,
  Int32List matchOut,
) {
  RangeError.checkValueInInterval(startPos, 0, source.length, 'startPos');
  if (table.unicode &&
      startPos > 0 &&
      startPos < source.length &&
      _isLeadSurrogate(source.codeUnitAt(startPos - 1)) &&
      _isTrailSurrogate(source.codeUnitAt(startPos))) {
    final stepped = runTableMatchAt(
      table,
      source,
      startPos - 1,
      regs,
      matchOut,
    );
    if (stepped >= 0) {
      return stepped;
    }
  }
  return runTableMatchAt(table, source, startPos, regs, matchOut);
}

/// Executes [table] against [source] at the exact UTF-16 offset [startPos]
/// (without mid-surrogate step-back; used by generated `Scanner.scan()` loops).
///
/// Writes `[matchStart, matchEnd]` into [matchOut] and returns the winning
/// 0-based `ruleId`, or `-1` on no match.
int runTableMatchAt(
  ScannerTable table,
  String source,
  int startPos,
  Int32List? regs,
  Int32List matchOut,
) {
  final end = source.length;
  RangeError.checkValueInInterval(startPos, 0, end, 'startPos');
  if (matchOut.length < 2) {
    throw ArgumentError.value(
      matchOut.length,
      'matchOut.length',
      'Expected matchOut length >= 2',
    );
  }

  final regCount = table.registerCount;
  if (regCount > 0) {
    if (regs == null || regs.length < regCount) {
      throw ArgumentError(
        'Expected non-null regs buffer of length >= $regCount',
      );
    }
    regs.fillRange(0, regCount, -1);
  }

  var state = _selectStartState(table, source, startPos);
  // Dead start state MUST return immediately before `state <= maxSpecial`.
  if (state == 0) {
    return -1;
  }

  final isRowDisp = table.isRowDisplacement;
  final strideShift = table.strideShift;
  final maxSpecial = table.maxSpecial;
  final asciiEc = table.asciiEc;
  final bmpHigh = table.bmpHigh;
  final bmpLow = table.bmpLow;
  final stateAcceptRule = table.stateAcceptRule;
  final stateAcceptTag = table.stateAcceptTag;
  final stateEofAcceptRule = table.stateEofAcceptRule;
  final stateEofAcceptTag = table.stateEofAcceptTag;
  final tagCmdOffsets = table.tagCmdOffsets;
  final tagCmdOps = table.tagCmdOps;
  final ruleMatchEndReg = table.ruleMatchEndReg;
  final trackEffectiveEnd = table.isLongestMatch && ruleMatchEndReg != null;

  var pos = startPos;
  var matchedRule = -1;
  var bestEnd = -1;
  Int32List? bestMeta;
  Int32List? bestRegs;
  if (trackEffectiveEnd) {
    bestMeta = Int32List(2)
      ..[0] = -1
      ..[1] = -1;
    if (regCount > 0) {
      bestRegs = Int32List(regCount)..fillRange(0, regCount, -1);
    }
  }

  // Pre-loop start-state `saveMarker` check (`state > 0` guaranteed above).
  if (state <= maxSpecial) {
    final stateIdx = isRowDisp ? state : (state >>> strideShift);
    final accRule = stateAcceptRule[stateIdx];
    if (accRule != 0) {
      final accTag = stateAcceptTag?[stateIdx] ?? 0;
      if (trackEffectiveEnd) {
        _updateLongestMatch(
          accRule - 1,
          accTag,
          pos,
          regs,
          regCount,
          tagCmdOffsets,
          tagCmdOps,
          ruleMatchEndReg,
          bestMeta!,
          bestRegs,
        );
      } else {
        if (accTag != 0 && regs != null) {
          _execTagCmd(tagCmdOffsets!, tagCmdOps!, accTag, pos, regs);
        }
        matchedRule = accRule - 1;
        bestEnd = pos;
      }
    }
  }

  var brokeOnDeadArc = false;
  if (!isRowDisp) {
    final trans = table.trans;
    final transTag = table.transTag;
    final transLaRule = table.transLookaheadRule;
    final transLaTag = table.transLookaheadTag;
    while (pos < end) {
      final c = source.codeUnitAt(pos);
      final ec = c < 0x80
          ? asciiEc[c]
          : bmpLow[(bmpHigh[c >> 6] << 6) | (c & 0x3F)];
      final slot = state | ec;
      var hadLookahead = false;
      if (transLaRule != null) {
        final laRule = transLaRule[slot];
        if (laRule != 0) {
          hadLookahead = true;
          final laTag = transLaTag?[slot] ?? 0;
          if (trackEffectiveEnd) {
            _updateLongestMatch(
              laRule - 1,
              laTag,
              pos,
              regs,
              regCount,
              tagCmdOffsets,
              tagCmdOps,
              ruleMatchEndReg,
              bestMeta!,
              bestRegs,
            );
          } else {
            if (laTag != 0 && regs != null) {
              _execTagCmd(tagCmdOffsets!, tagCmdOps!, laTag, pos, regs);
            }
            matchedRule = laRule - 1;
            bestEnd = pos;
          }
        }
      }
      final next = trans[slot];
      if (next <= maxSpecial) {
        if (next == 0) {
          if (state > maxSpecial && !hadLookahead) {
            final stateIdx = state >>> strideShift;
            final accRule = stateAcceptRule[stateIdx];
            if (accRule != 0) {
              final accTag = stateAcceptTag?[stateIdx] ?? 0;
              if (trackEffectiveEnd) {
                _updateLongestMatch(
                  accRule - 1,
                  accTag,
                  pos,
                  regs,
                  regCount,
                  tagCmdOffsets,
                  tagCmdOps,
                  ruleMatchEndReg,
                  bestMeta!,
                  bestRegs,
                );
              } else {
                if (accTag != 0 && regs != null) {
                  _execTagCmd(tagCmdOffsets!, tagCmdOps!, accTag, pos, regs);
                }
                matchedRule = accRule - 1;
                bestEnd = pos;
              }
            }
          }
          brokeOnDeadArc = true;
          break;
        }
        if (transTag != null && regs != null) {
          final cmdId = transTag[slot];
          if (cmdId != 0) {
            _execTagCmd(tagCmdOffsets!, tagCmdOps!, cmdId, pos, regs);
          }
        }
        state = next;
        pos++;
        final nextIdx = state >>> strideShift;
        final accRule = stateAcceptRule[nextIdx];
        if (accRule != 0) {
          final accTag = stateAcceptTag?[nextIdx] ?? 0;
          if (trackEffectiveEnd) {
            _updateLongestMatch(
              accRule - 1,
              accTag,
              pos,
              regs,
              regCount,
              tagCmdOffsets,
              tagCmdOps,
              ruleMatchEndReg,
              bestMeta!,
              bestRegs,
            );
          } else {
            if (accTag != 0 && regs != null) {
              _execTagCmd(tagCmdOffsets!, tagCmdOps!, accTag, pos, regs);
            }
            matchedRule = accRule - 1;
            bestEnd = pos;
          }
        }
        continue;
      }
      if (transTag != null && regs != null) {
        final cmdId = transTag[slot];
        if (cmdId != 0) {
          _execTagCmd(tagCmdOffsets!, tagCmdOps!, cmdId, pos, regs);
        }
      }
      state = next;
      pos++;
    }
  } else {
    final base = table.base;
    final check = table.check;
    final nextState = table.nextState;
    final defaultState = table.defaultState;
    final defaultTag = table.defaultTag;
    final nextTag = table.nextTag;
    final nextLaRule = table.nextLookaheadRule;
    final nextLaTag = table.nextLookaheadTag;
    final hasRowTags = nextTag != null || defaultTag != null;
    while (pos < end) {
      final c = source.codeUnitAt(pos);
      final ec = c < 0x80
          ? asciiEc[c]
          : bmpLow[(bmpHigh[c >> 6] << 6) | (c & 0x3F)];
      final idx = base[state] + ec;
      final hit = check[idx] == state;
      var hadLookahead = false;
      if (hit && nextLaRule != null) {
        final laRule = nextLaRule[idx];
        if (laRule != 0) {
          hadLookahead = true;
          final laTag = nextLaTag?[idx] ?? 0;
          if (trackEffectiveEnd) {
            _updateLongestMatch(
              laRule - 1,
              laTag,
              pos,
              regs,
              regCount,
              tagCmdOffsets,
              tagCmdOps,
              ruleMatchEndReg,
              bestMeta!,
              bestRegs,
            );
          } else {
            if (laTag != 0 && regs != null) {
              _execTagCmd(tagCmdOffsets!, tagCmdOps!, laTag, pos, regs);
            }
            matchedRule = laRule - 1;
            bestEnd = pos;
          }
        }
      }
      final next = hit ? nextState[idx] : defaultState[state];
      if (next <= maxSpecial) {
        if (next == 0) {
          if (state > maxSpecial && !hadLookahead) {
            final accRule = stateAcceptRule[state];
            if (accRule != 0) {
              final accTag = stateAcceptTag?[state] ?? 0;
              if (trackEffectiveEnd) {
                _updateLongestMatch(
                  accRule - 1,
                  accTag,
                  pos,
                  regs,
                  regCount,
                  tagCmdOffsets,
                  tagCmdOps,
                  ruleMatchEndReg,
                  bestMeta!,
                  bestRegs,
                );
              } else {
                if (accTag != 0 && regs != null) {
                  _execTagCmd(tagCmdOffsets!, tagCmdOps!, accTag, pos, regs);
                }
                matchedRule = accRule - 1;
                bestEnd = pos;
              }
            }
          }
          brokeOnDeadArc = true;
          break;
        }
        if (hasRowTags && regs != null) {
          final cmdId = hit ? (nextTag?[idx] ?? 0) : (defaultTag?[state] ?? 0);
          if (cmdId != 0) {
            _execTagCmd(tagCmdOffsets!, tagCmdOps!, cmdId, pos, regs);
          }
        }
        state = next;
        pos++;
        final accRule = stateAcceptRule[state];
        if (accRule != 0) {
          final accTag = stateAcceptTag?[state] ?? 0;
          if (trackEffectiveEnd) {
            _updateLongestMatch(
              accRule - 1,
              accTag,
              pos,
              regs,
              regCount,
              tagCmdOffsets,
              tagCmdOps,
              ruleMatchEndReg,
              bestMeta!,
              bestRegs,
            );
          } else {
            if (accTag != 0 && regs != null) {
              _execTagCmd(tagCmdOffsets!, tagCmdOps!, accTag, pos, regs);
            }
            matchedRule = accRule - 1;
            bestEnd = pos;
          }
        }
        continue;
      }
      if (hasRowTags && regs != null) {
        final cmdId = hit ? (nextTag?[idx] ?? 0) : (defaultTag?[state] ?? 0);
        if (cmdId != 0) {
          _execTagCmd(tagCmdOffsets!, tagCmdOps!, cmdId, pos, regs);
        }
      }
      state = next;
      pos++;
    }
  }

  // Post-loop EOF check: strictly guarded by `!brokeOnDeadArc && state > maxSpecial`
  // so `saveMarker` states NEVER double-execute non-idempotent `eofTagCmd`.
  if (!brokeOnDeadArc && state > maxSpecial) {
    final stateIdx = isRowDisp ? state : (state >>> strideShift);
    final eofRule = stateEofAcceptRule[stateIdx];
    if (eofRule != 0) {
      final eofTag = stateEofAcceptTag?[stateIdx] ?? 0;
      if (trackEffectiveEnd) {
        _updateLongestMatch(
          eofRule - 1,
          eofTag,
          pos,
          regs,
          regCount,
          tagCmdOffsets,
          tagCmdOps,
          ruleMatchEndReg,
          bestMeta!,
          bestRegs,
        );
      } else {
        if (eofTag != 0 && regs != null) {
          _execTagCmd(tagCmdOffsets!, tagCmdOps!, eofTag, pos, regs);
        }
        matchedRule = eofRule - 1;
        bestEnd = pos;
      }
    }
  }

  if (trackEffectiveEnd) {
    final winRule = bestMeta![0];
    if (winRule < 0) {
      return -1;
    }
    if (bestRegs != null && regs != null) {
      regs.setRange(0, regCount, bestRegs);
    }
    matchOut[0] = startPos;
    matchOut[1] = bestMeta[1];
    return winRule;
  }

  if (matchedRule < 0) {
    return -1;
  }
  var matchEnd = bestEnd;
  if (ruleMatchEndReg != null) {
    final endReg = ruleMatchEndReg[matchedRule];
    if (endReg != ScannerTable.sentinel && regs != null && regs[endReg] >= 0) {
      matchEnd = regs[endReg];
    }
  }
  matchOut[0] = startPos;
  matchOut[1] = matchEnd;
  return matchedRule;
}

void _updateLongestMatch(
  int candRule,
  int tagCmdId,
  int atPos,
  Int32List? regs,
  int regCount,
  Uint16List? tagCmdOffsets,
  Uint16List? tagCmdOps,
  Uint16List ruleMatchEndReg,
  Int32List bestMeta,
  Int32List? bestRegs,
) {
  if (tagCmdId != 0 && regs != null) {
    _execTagCmd(tagCmdOffsets!, tagCmdOps!, tagCmdId, atPos, regs);
  }
  final endReg = ruleMatchEndReg[candRule];
  final candEnd =
      (endReg != ScannerTable.sentinel && regs != null && regs[endReg] >= 0)
      ? regs[endReg]
      : atPos;
  final bestRule = bestMeta[0];
  final bestEnd = bestMeta[1];
  if (bestRule < 0 ||
      candEnd > bestEnd ||
      (candEnd == bestEnd && candRule <= bestRule)) {
    bestMeta[0] = candRule;
    bestMeta[1] = candEnd;
    if (bestRegs != null && regs != null) {
      bestRegs.setRange(0, regCount, regs);
    }
  }
}

int _selectStartState(ScannerTable table, String source, int startPos) {
  if (startPos == 0) {
    return table.startOfInput;
  }
  final prev = source.codeUnitAt(startPos - 1);
  if (prev == 0x0A || prev == 0x0D || prev == 0x2028 || prev == 0x2029) {
    return table.afterLineTerminator;
  }
  if (_isAsciiWord(prev)) {
    return table.afterWord;
  }
  if (table.unicode &&
      table.unicodeIgnoreCaseWordBoundary &&
      (prev == 0x017F || prev == 0x212A)) {
    return table.afterUnicodeIgnoreCaseWord;
  }
  if (table.unicode && _isLeadSurrogate(prev)) {
    return table.afterLeadSurrogate;
  }
  return table.afterNonWord;
}

bool _isLeadSurrogate(int c) => (c & 0xFC00) == 0xD800;
bool _isTrailSurrogate(int c) => (c & 0xFC00) == 0xDC00;

bool _isAsciiWord(int c) =>
    (c >= 0x30 && c <= 0x39) ||
    (c >= 0x41 && c <= 0x5A) ||
    c == 0x5F ||
    (c >= 0x61 && c <= 0x7A);

void _execTagCmd(
  Uint16List tagCmdOffsets,
  Uint16List tagCmdOps,
  int cmdId,
  int pos,
  Int32List regs,
) {
  final stop = tagCmdOffsets[cmdId + 1] * 3;
  for (var i = tagCmdOffsets[cmdId] * 3; i < stop; i += 3) {
    final opKind = tagCmdOps[i];
    final dst = tagCmdOps[i + 1];
    if (opKind == ScannerTable.opSetPos) {
      regs[dst] = pos;
    } else if (opKind == ScannerTable.opSetNeg) {
      regs[dst] = -1;
    } else {
      regs[dst] = regs[tagCmdOps[i + 2]];
    }
  }
}

/// Validates all structural and 16-bit bounds invariants on [table].
///
/// Throws if any structural or bounds invariant is violated.
void validateScannerTable(ScannerTable table) {
  if (!table.unicode && table.unicodeIgnoreCaseWordBoundary) {
    throw ArgumentError(
      'unicodeIgnoreCaseWordBoundary cannot be true when unicode is false',
    );
  }

  // 1. Classifier invariants.
  final classCount = table.classCount;
  const maxClassCount = ScannerTable.maxTableValue + 1;
  if (classCount < 2 || classCount > maxClassCount) {
    throw ArgumentError.value(
      classCount,
      'classCount',
      'Expected 2..$maxClassCount',
    );
  }
  if (table.asciiEc.length != 128) {
    throw ArgumentError.value(
      table.asciiEc.length,
      'asciiEc.length',
      'Expected 128',
    );
  }
  if (table.bmpHigh.length != 1024) {
    throw ArgumentError.value(
      table.bmpHigh.length,
      'bmpHigh.length',
      'Expected 1024',
    );
  }
  if (table.bmpLow.isEmpty || table.bmpLow.length % 64 != 0) {
    throw ArgumentError.value(
      table.bmpLow.length,
      'bmpLow.length',
      'Expected positive multiple of 64',
    );
  }
  final numBlocks = table.bmpLow.length ~/ 64;
  for (var i = 0; i < 1024; i++) {
    final block = table.bmpHigh[i];
    if (block >= numBlocks) {
      throw ArgumentError(
        'bmpHigh[$i] ($block) >= numBlocks ($numBlocks)',
      );
    }
  }
  for (var i = 0; i < 128; i++) {
    final ec = table.asciiEc[i];
    if (ec < 1 || ec >= classCount) {
      throw ArgumentError(
        'asciiEc[$i] ($ec) out of bounds 1..${classCount - 1}',
      );
    }
  }
  for (var i = 0; i < table.bmpLow.length; i++) {
    final ec = table.bmpLow[i];
    if (ec < 1 || ec >= classCount) {
      throw ArgumentError(
        'bmpLow[$i] ($ec) out of bounds 1..${classCount - 1}',
      );
    }
  }

  // 2. Acceptance & register invariants.
  if (table.stateAcceptRule.isEmpty) {
    throw ArgumentError('stateAcceptRule must have length >= 1');
  }
  final stateCount = table.stateAcceptRule.length - 1;
  if (table.stateAcceptRule[0] != 0) {
    throw ArgumentError('stateAcceptRule[0] (dead state) must be 0');
  }
  if (table.stateEofAcceptRule.length != stateCount + 1) {
    throw ArgumentError(
      'stateEofAcceptRule.length (${table.stateEofAcceptRule.length}) != '
      'stateCount + 1 (${stateCount + 1})',
    );
  }
  if (table.stateEofAcceptRule[0] != 0) {
    throw ArgumentError('stateEofAcceptRule[0] (dead state) must be 0');
  }
  if (table.registerCount < 0 || table.registerCount >= ScannerTable.sentinel) {
    throw ArgumentError.value(
      table.registerCount,
      'registerCount',
      'Expected 0..${ScannerTable.sentinel - 1}',
    );
  }
  if (table.stateAcceptTag != null &&
      table.stateAcceptTag!.length != stateCount + 1) {
    throw ArgumentError(
      'stateAcceptTag.length (${table.stateAcceptTag!.length}) != '
      'stateCount + 1 (${stateCount + 1})',
    );
  }
  if (table.stateEofAcceptTag != null &&
      table.stateEofAcceptTag!.length != stateCount + 1) {
    throw ArgumentError(
      'stateEofAcceptTag.length (${table.stateEofAcceptTag!.length}) != '
      'stateCount + 1 (${stateCount + 1})',
    );
  }

  // 3. Tag bytecode invariants.
  final tagCmdOffsets = table.tagCmdOffsets;
  final tagCmdOps = table.tagCmdOps;
  if ((tagCmdOffsets == null) != (tagCmdOps == null)) {
    throw ArgumentError(
      'tagCmdOffsets and tagCmdOps must both be null or both be non-null',
    );
  }
  var tagCmdCount = 0;
  if (tagCmdOffsets == null) {
    for (final entry in <String, Uint16List?>{
      'stateAcceptTag': table.stateAcceptTag,
      'stateEofAcceptTag': table.stateEofAcceptTag,
      'transTag': table.transTag,
      'transLookaheadTag': table.transLookaheadTag,
      'defaultTag': table.defaultTag,
      'nextTag': table.nextTag,
      'nextLookaheadTag': table.nextLookaheadTag,
    }.entries) {
      if (entry.value != null) {
        throw ArgumentError(
          '${entry.key} must be null when tagCmdOffsets/tagCmdOps are null',
        );
      }
    }
  } else {
    if (tagCmdOffsets.length < 2) {
      throw ArgumentError('tagCmdOffsets must have length >= 2');
    }
    if (tagCmdOffsets[0] != 0 || tagCmdOffsets[1] != 0) {
      throw ArgumentError(
        'tagCmdOffsets[0] and tagCmdOffsets[1] must both be 0 (empty cmd 0)',
      );
    }
    for (var i = 1; i < tagCmdOffsets.length; i++) {
      if (tagCmdOffsets[i] < tagCmdOffsets[i - 1]) {
        throw ArgumentError(
          'tagCmdOffsets is not monotonic at index $i',
        );
      }
    }
    if (tagCmdOps!.length % 3 != 0) {
      throw ArgumentError(
        'tagCmdOps.length (${tagCmdOps.length}) must be a multiple of 3',
      );
    }
    final expectedOpsLen = tagCmdOffsets[tagCmdOffsets.length - 1] * 3;
    if (expectedOpsLen != tagCmdOps.length) {
      throw ArgumentError(
        'tagCmdOffsets.last * 3 ($expectedOpsLen) != '
        'tagCmdOps.length (${tagCmdOps.length})',
      );
    }
    for (var i = 0; i < tagCmdOps.length; i += 3) {
      final opKind = tagCmdOps[i];
      final dst = tagCmdOps[i + 1];
      final src = tagCmdOps[i + 2];
      if (opKind > ScannerTable.opCopy) {
        throw ArgumentError('tagCmdOps[$i] invalid opKind $opKind');
      }
      if (dst >= table.registerCount) {
        throw ArgumentError(
          'tagCmdOps[${i + 1}] dst ($dst) >= registerCount '
          '(${table.registerCount})',
        );
      }
      if (opKind == ScannerTable.opCopy && src >= table.registerCount) {
        throw ArgumentError(
          'tagCmdOps[${i + 2}] copy src ($src) >= registerCount '
          '(${table.registerCount})',
        );
      }
    }
    tagCmdCount = tagCmdOffsets.length - 1;
    _checkTagIds(table.stateAcceptTag, tagCmdCount, 'stateAcceptTag');
    _checkTagIds(table.stateEofAcceptTag, tagCmdCount, 'stateEofAcceptTag');
  }

  // Per-state unconditional acceptance <-> EOF consistency & tag cleanliness
  // (including dead state 0).
  for (var s = 0; s <= stateCount; s++) {
    final accRule = table.stateAcceptRule[s];
    final accTag = table.stateAcceptTag?[s] ?? 0;
    final eofRule = table.stateEofAcceptRule[s];
    final eofTag = table.stateEofAcceptTag?[s] ?? 0;
    if (accRule == 0 && accTag != 0) {
      throw ArgumentError(
        'stateAcceptTag[$s] ($accTag) must be 0 when stateAcceptRule[$s] is 0',
      );
    }
    if (eofRule == 0 && eofTag != 0) {
      throw ArgumentError(
        'stateEofAcceptTag[$s] ($eofTag) must be 0 when '
        'stateEofAcceptRule[$s] is 0',
      );
    }
    if (accRule != 0 && (eofRule != accRule || eofTag != accTag)) {
      throw ArgumentError(
        'State $s has stateAcceptRule=$accRule, so stateEofAcceptRule '
        '($eofRule) and stateEofAcceptTag ($eofTag) must match '
        'stateAcceptRule and stateAcceptTag ($accTag)',
      );
    }
  }

  // 4. Layout-specific invariants.
  final startEntries = <String, int>{
    'startOfInput': table.startOfInput,
    'afterLineTerminator': table.afterLineTerminator,
    'afterWord': table.afterWord,
    'afterUnicodeIgnoreCaseWord': table.afterUnicodeIgnoreCaseWord,
    'afterLeadSurrogate': table.afterLeadSurrogate,
    'afterNonWord': table.afterNonWord,
  };

  if (!table.isRowDisplacement) {
    final shift = table.strideShift;
    if (shift < 1 || shift > 15) {
      throw ArgumentError.value(
        shift,
        'strideShift',
        'Expected 1..15 for equivalenceStride',
      );
    }
    final stride = 1 << shift;
    if (stride < classCount) {
      throw ArgumentError(
        'stride ($stride) must be >= classCount ($classCount)',
      );
    }
    final maxShift = stateCount << shift;
    if (maxShift > ScannerTable.maxTableValue) {
      throw ArgumentError(
        'stateCount << strideShift ($maxShift) exceeds 16-bit limit '
        '${ScannerTable.maxTableValue}',
      );
    }
    final mask = stride - 1;
    if (table.maxSpecial < 0 ||
        table.maxSpecial > maxShift ||
        (table.maxSpecial & mask) != 0) {
      throw ArgumentError(
        'maxSpecial (${table.maxSpecial}) is out of bounds or unaligned for '
        'strideShift $shift',
      );
    }
    final maxSpecialIndex = table.maxSpecial >>> shift;
    if (maxSpecialIndex > 0 && !table.needsMarker) {
      throw ArgumentError(
        'maxSpecial (${table.maxSpecial}) > 0 requires needsMarker to be true',
      );
    }
    for (var s = 1; s <= maxSpecialIndex; s++) {
      if (table.stateAcceptRule[s] == 0) {
        throw ArgumentError(
          'Special (saveMarker) state $s must have stateAcceptRule[$s] != 0',
        );
      }
    }
    for (final entry in startEntries.entries) {
      final v = entry.value;
      if (v < 0 || v > maxShift || (v & mask) != 0) {
        throw ArgumentError(
          '${entry.key} ($v) is out of bounds or unaligned for '
          'strideShift $shift',
        );
      }
    }
    final expectedTransLen = (stateCount + 1) * stride;
    if (table.trans.length != expectedTransLen) {
      throw ArgumentError(
        'trans.length (${table.trans.length}) != '
        '(stateCount + 1) * stride ($expectedTransLen)',
      );
    }
    for (var i = 0; i < table.trans.length; i++) {
      final target = table.trans[i];
      if (target > maxShift || (target & mask) != 0) {
        throw ArgumentError(
          'trans[$i] ($target) is out of bounds or unaligned for '
          'strideShift $shift',
        );
      }
    }
    if (table.transTag != null) {
      if (table.transTag!.length != expectedTransLen) {
        throw ArgumentError(
          'transTag.length (${table.transTag!.length}) != $expectedTransLen',
        );
      }
      _checkTagIds(table.transTag, tagCmdCount, 'transTag');
    }
    if (table.transLookaheadRule != null &&
        table.transLookaheadRule!.length != expectedTransLen) {
      throw ArgumentError(
        'transLookaheadRule.length (${table.transLookaheadRule!.length}) != '
        '$expectedTransLen',
      );
    }
    if (table.transLookaheadTag != null) {
      if (table.transLookaheadRule == null) {
        throw ArgumentError(
          'transLookaheadTag requires transLookaheadRule to be non-null',
        );
      }
      if (table.transLookaheadTag!.length != expectedTransLen) {
        throw ArgumentError(
          'transLookaheadTag.length (${table.transLookaheadTag!.length}) != '
          '$expectedTransLen',
        );
      }
      _checkTagIds(table.transLookaheadTag, tagCmdCount, 'transLookaheadTag');
    }
    for (var slot = 0; slot < stride; slot++) {
      if (table.trans[slot] != 0) {
        throw ArgumentError('Dead state row trans[$slot] must be 0');
      }
      if ((table.transTag?[slot] ?? 0) != 0) {
        throw ArgumentError('Dead state row transTag[$slot] must be 0');
      }
      if ((table.transLookaheadRule?[slot] ?? 0) != 0) {
        throw ArgumentError(
          'Dead state row transLookaheadRule[$slot] must be 0',
        );
      }
      if ((table.transLookaheadTag?[slot] ?? 0) != 0) {
        throw ArgumentError(
          'Dead state row transLookaheadTag[$slot] must be 0',
        );
      }
    }
    for (var s = 1; s <= stateCount; s++) {
      final rowOffset = s << shift;
      final hasAccept = table.stateAcceptRule[s] != 0;
      for (var ec = 0; ec < stride; ec++) {
        final slot = rowOffset | ec;
        if (table.trans[slot] == 0 && (table.transTag?[slot] ?? 0) != 0) {
          throw ArgumentError(
            'transTag[$slot] must be 0 when trans[$slot] is 0',
          );
        }
        final laRule = table.transLookaheadRule?[slot] ?? 0;
        if (laRule != 0 && hasAccept) {
          throw ArgumentError(
            'State $s with stateAcceptRule != 0 must not have '
            'transLookaheadRule[$slot] != 0',
          );
        }
        if (laRule == 0 && (table.transLookaheadTag?[slot] ?? 0) != 0) {
          throw ArgumentError(
            'transLookaheadTag[$slot] must be 0 when '
            'transLookaheadRule[$slot] is 0',
          );
        }
      }
    }
  } else {
    if (table.strideShift != 0) {
      throw ArgumentError.value(
        table.strideShift,
        'strideShift',
        'Expected 0 for rowDisplacement',
      );
    }
    if (stateCount >= ScannerTable.sentinel) {
      throw ArgumentError(
        'rowDisplacement stateCount ($stateCount) must be <= '
        '${ScannerTable.sentinel - 1}',
      );
    }
    if (table.maxSpecial < 0 || table.maxSpecial > stateCount) {
      throw ArgumentError(
        'maxSpecial (${table.maxSpecial}) out of bounds 0..$stateCount',
      );
    }
    if (table.maxSpecial > 0 && !table.needsMarker) {
      throw ArgumentError(
        'maxSpecial (${table.maxSpecial}) > 0 requires needsMarker to be true',
      );
    }
    for (var s = 1; s <= table.maxSpecial; s++) {
      if (table.stateAcceptRule[s] == 0) {
        throw ArgumentError(
          'Special (saveMarker) state $s must have stateAcceptRule[$s] != 0',
        );
      }
    }
    for (final entry in startEntries.entries) {
      if (entry.value < 0 || entry.value > stateCount) {
        throw ArgumentError(
          '${entry.key} (${entry.value}) out of bounds 0..$stateCount',
        );
      }
    }
    if (table.base.length != stateCount + 1) {
      throw ArgumentError(
        'base.length (${table.base.length}) != stateCount + 1 '
        '(${stateCount + 1})',
      );
    }
    if (table.defaultState.length != stateCount + 1) {
      throw ArgumentError(
        'defaultState.length (${table.defaultState.length}) != '
        'stateCount + 1 (${stateCount + 1})',
      );
    }
    if (table.defaultState[0] != 0) {
      throw ArgumentError('defaultState[0] (dead state) must be 0');
    }
    var maxBase = 0;
    for (var i = 0; i <= stateCount; i++) {
      final b = table.base[i];
      if (b > maxBase) {
        maxBase = b;
      }
      final defTarget = table.defaultState[i];
      if (defTarget > stateCount) {
        throw ArgumentError(
          'defaultState[$i] ($defTarget) > stateCount ($stateCount)',
        );
      }
    }
    if (table.check.length < maxBase + classCount) {
      throw ArgumentError(
        'check.length (${table.check.length}) must be >= '
        'max(base) + classCount (${maxBase + classCount})',
      );
    }
    if (table.nextState.length != table.check.length) {
      throw ArgumentError(
        'nextState.length (${table.nextState.length}) != '
        'check.length (${table.check.length})',
      );
    }
    for (var i = 0; i < table.check.length; i++) {
      final owner = table.check[i];
      if (owner != ScannerTable.sentinel && (owner < 1 || owner > stateCount)) {
        throw ArgumentError(
          'check[$i] ($owner) must be 0xFFFF sentinel or in 1..$stateCount',
        );
      }
      final target = table.nextState[i];
      if (target > stateCount) {
        throw ArgumentError(
          'nextState[$i] ($target) > stateCount ($stateCount)',
        );
      }
    }
    if (table.defaultTag != null) {
      if (table.defaultTag!.length != stateCount + 1) {
        throw ArgumentError(
          'defaultTag.length (${table.defaultTag!.length}) != '
          'stateCount + 1 (${stateCount + 1})',
        );
      }
      _checkTagIds(table.defaultTag, tagCmdCount, 'defaultTag');
    }
    if (table.nextTag != null) {
      if (table.nextTag!.length != table.check.length) {
        throw ArgumentError(
          'nextTag.length (${table.nextTag!.length}) != '
          'check.length (${table.check.length})',
        );
      }
      _checkTagIds(table.nextTag, tagCmdCount, 'nextTag');
    }
    if (table.nextLookaheadRule != null &&
        table.nextLookaheadRule!.length != table.check.length) {
      throw ArgumentError(
        'nextLookaheadRule.length (${table.nextLookaheadRule!.length}) != '
        'check.length (${table.check.length})',
      );
    }
    if (table.nextLookaheadTag != null) {
      if (table.nextLookaheadRule == null) {
        throw ArgumentError(
          'nextLookaheadTag requires nextLookaheadRule to be non-null',
        );
      }
      if (table.nextLookaheadTag!.length != table.check.length) {
        throw ArgumentError(
          'nextLookaheadTag.length (${table.nextLookaheadTag!.length}) != '
          'check.length (${table.check.length})',
        );
      }
      _checkTagIds(table.nextLookaheadTag, tagCmdCount, 'nextLookaheadTag');
    }
    for (var s = 0; s <= stateCount; s++) {
      if (table.defaultState[s] == 0 && (table.defaultTag?[s] ?? 0) != 0) {
        throw ArgumentError(
          'defaultTag[$s] must be 0 when defaultState[$s] is 0',
        );
      }
    }
    for (var idx = 0; idx < table.check.length; idx++) {
      final owner = table.check[idx];
      if (owner != ScannerTable.sentinel) {
        if (table.nextState[idx] == 0 && (table.nextTag?[idx] ?? 0) != 0) {
          throw ArgumentError(
            'nextTag[$idx] must be 0 when nextState[$idx] is 0',
          );
        }
        final laRule = table.nextLookaheadRule?[idx] ?? 0;
        if (laRule != 0 && table.stateAcceptRule[owner] != 0) {
          throw ArgumentError(
            'State $owner with stateAcceptRule != 0 must not have '
            'nextLookaheadRule[$idx] != 0',
          );
        }
        if (laRule == 0 && (table.nextLookaheadTag?[idx] ?? 0) != 0) {
          throw ArgumentError(
            'nextLookaheadTag[$idx] must be 0 when '
            'nextLookaheadRule[$idx] is 0',
          );
        }
      }
    }
  }

  // 5. ruleMatchEndReg invariants.
  final ruleMatchEndReg = table.ruleMatchEndReg;
  if (ruleMatchEndReg != null) {
    final ruleCount = ruleMatchEndReg.length;
    if (ruleCount == 0) {
      throw ArgumentError('ruleMatchEndReg must be null instead of empty');
    }
    var hasActiveMatchEndReg = false;
    for (var i = 0; i < ruleCount; i++) {
      final reg = ruleMatchEndReg[i];
      if (reg != ScannerTable.sentinel) {
        if (reg >= table.registerCount) {
          throw ArgumentError(
            'ruleMatchEndReg[$i] ($reg) must be 0xFFFF or < registerCount '
            '(${table.registerCount})',
          );
        }
        hasActiveMatchEndReg = true;
      }
    }
    if (!hasActiveMatchEndReg) {
      throw ArgumentError(
        'ruleMatchEndReg must be null when all entries are 0xFFFF',
      );
    }
    _checkRuleIds(table.stateAcceptRule, ruleCount, 'stateAcceptRule');
    _checkRuleIds(table.stateEofAcceptRule, ruleCount, 'stateEofAcceptRule');
    _checkRuleIds(table.transLookaheadRule, ruleCount, 'transLookaheadRule');
    _checkRuleIds(table.nextLookaheadRule, ruleCount, 'nextLookaheadRule');
  }
}

void _checkTagIds(Uint16List? table, int tagCmdCount, String name) {
  if (table == null) {
    return;
  }
  for (var i = 0; i < table.length; i++) {
    final id = table[i];
    if (id >= tagCmdCount) {
      throw ArgumentError(
        '$name[$i] tagCmdId ($id) >= tagCmdCount ($tagCmdCount)',
      );
    }
  }
}

void _checkRuleIds(Uint16List? table, int ruleCount, String name) {
  if (table == null) {
    return;
  }
  for (var i = 0; i < table.length; i++) {
    final rulePlusOne = table[i];
    if (rulePlusOne != 0 && (rulePlusOne - 1) >= ruleCount) {
      throw ArgumentError(
        '$name[$i] ruleId (${rulePlusOne - 1}) >= ruleMatchEndReg.length '
        '($ruleCount)',
      );
    }
  }
}
