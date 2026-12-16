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

import 'package:meta/meta.dart';

import 'determinize.dart';
import 'ir.dart';

/// Minimizes [tdfa] using the Valmari-Lehtinen `O((n + m) log n)` algorithm
/// over flat 6-array refinable partitions.
///
/// - Prunes states unreachable from [Tdfa.startStates].
/// - Normalizes away pure dead arcs (`to == null && lookaheadAcceptRule == null`)
///   and models dead lookahead-only arcs (`to == null && lookaheadAcceptRule != null`)
///   via an explicit singleton `DEAD` state so partial-DFA bisimulation is exact.
/// - Minimizes on the 5-tuple state key
///   `(acceptRule, finalTagCmd, eofAcceptRule, eofTagCmd, saveMarker)` and
///   4-tuple transition label
///   `(classId, tagCmd, lookaheadAcceptRule, lookaheadTagCmd)`.
/// - Deterministically renumbers output states `0..S-1` in canonical BFS order
///   from `startStates.values`, compacts `tagCommands` (`tagCommands[0] == []`),
///   and preserves `fallthru`, `needsMarker`, and `fallbackAnalyzed`.
/// - Strictly non-mutating: returns a fresh [Tdfa] without modifying [tdfa].
Tdfa minimizeTdfa(Tdfa tdfa) {
  final oldStates = tdfa.states;
  final oldCount = oldStates.length;

  // 1. Canonicalize existing tag commands so structurally identical commands
  //    collapse before initial partitioning.
  final (oldCmdToCanon, canonTagCommands) = _canonicalizeTagCommands(
    tdfa.tagCommands,
  );

  // 2. Reachability pruning in canonical BFS order from startStates.values.
  final oldToReachable = Int32List(oldCount)..fillRange(0, oldCount, -1);
  final reachableOldIds = <int>[];
  final sortedTransByReachable = <List<TdfaTransition>>[];

  void enqueueOld(int oldId) {
    if (oldToReachable[oldId] == -1) {
      oldToReachable[oldId] = reachableOldIds.length;
      reachableOldIds.add(oldId);
    }
  }

  for (final startId in tdfa.startStates.values) {
    enqueueOld(startId);
  }

  var cursor = 0;
  while (cursor < reachableOldIds.length) {
    final oldId = reachableOldIds[cursor++];
    final kept = _normalizedSortedTransitions(oldStates[oldId].transitions);
    sortedTransByReachable.add(kept);
    for (final t in kept) {
      final to = t.to;
      if (to != null) {
        enqueueOld(to);
      }
    }
  }

  final n = reachableOldIds.length;

  // 3. Detect whether an explicit singleton DEAD state is needed for dead
  //    lookahead-only arcs (to == null && lookaheadAcceptRule != null).
  var hasDeadLookahead = false;
  var m = 0;
  for (var r = 0; r < n; r++) {
    final kept = sortedTransByReachable[r];
    m += kept.length;
    if (!hasDeadLookahead) {
      for (final t in kept) {
        if (t.to == null) {
          hasDeadLookahead = true;
          break;
        }
      }
    }
  }

  final nTotal = hasDeadLookahead ? n + 1 : n;
  final deadStateId = n;

  // 4. Initial state partition by 5-tuple state key (+ singleton DEAD block).
  final stateGroupOf = Int32List(nTotal);
  final stateKeyToGroup = <_StateInitKey, int>{};
  var initBlockCount = 0;

  for (var r = 0; r < n; r++) {
    final s = oldStates[reachableOldIds[r]];
    final key = _StateInitKey(
      acceptRule: s.acceptRule,
      finalTagCmd: s.acceptRule != null ? oldCmdToCanon[s.finalTagCmd] : 0,
      eofAcceptRule: s.eofAcceptRule,
      eofTagCmd: s.eofAcceptRule != null ? oldCmdToCanon[s.eofTagCmd] : 0,
      saveMarker: s.saveMarker,
    );
    var group = stateKeyToGroup[key];
    if (group == null) {
      group = initBlockCount++;
      stateKeyToGroup[key] = group;
    }
    stateGroupOf[r] = group;
  }

  if (hasDeadLookahead) {
    stateGroupOf[deadStateId] = initBlockCount++;
  }

  final blocks = _RefinablePartition.fromGroupIds(stateGroupOf, initBlockCount);

  // 5. Run Valmari-Lehtinen refinement if there are any transitions.
  if (m > 0) {
    final transFrom = Int32List(m);
    final transTo = Int32List(m);
    final transCordGroup = Int32List(m);
    final inDegree = Int32List(nTotal);

    final labelToId = <_TransLabelKey, int>{};
    var labelCount = 0;
    final cordKeyToGroup = <_CordInitKey, int>{};
    var initCordCount = 0;

    var ti = 0;
    for (var r = 0; r < n; r++) {
      final kept = sortedTransByReachable[r];
      for (var j = 0; j < kept.length; j++) {
        final t = kept[j];
        final to = t.to != null ? oldToReachable[t.to!] : deadStateId;
        final labelKey = _TransLabelKey(
          classId: t.classId,
          tagCmd: t.to != null ? oldCmdToCanon[t.tagCmd] : 0,
          lookaheadAcceptRule: t.lookaheadAcceptRule,
          lookaheadTagCmd: t.lookaheadAcceptRule != null
              ? oldCmdToCanon[t.lookaheadTagCmd]
              : 0,
        );
        var labelId = labelToId[labelKey];
        if (labelId == null) {
          labelId = labelCount++;
          labelToId[labelKey] = labelId;
        }

        final targetBlock = blocks.setOf[to];
        final cordKey = _CordInitKey(labelId, targetBlock);
        var cordGroup = cordKeyToGroup[cordKey];
        if (cordGroup == null) {
          cordGroup = initCordCount++;
          cordKeyToGroup[cordKey] = cordGroup;
        }

        transFrom[ti] = r;
        transTo[ti] = to;
        transCordGroup[ti] = cordGroup;
        inDegree[to]++;
        ti++;
      }
    }

    // Build flat CSR incoming-transition adjacency: inTrans[inHead[q]..inHead[q+1]).
    final inHead = Int32List(nTotal + 1);
    for (var q = 0; q < nTotal; q++) {
      inHead[q + 1] = inHead[q] + inDegree[q];
    }
    final inWrite = Int32List.fromList(inHead);
    final inTrans = Int32List(m);
    for (var t = 0; t < m; t++) {
      final to = transTo[t];
      inTrans[inWrite[to]++] = t;
    }

    final cords = _RefinablePartition.fromGroupIds(
      transCordGroup,
      initCordCount,
    );

    // Seed ALL initial cords into worklist for partial-DFA completeness.
    final worklist = Int32List(m);
    var wHead = 0;
    var wTail = initCordCount;
    for (var c = 0; c < initCordCount; c++) {
      worklist[c] = c;
    }

    final newBlocks = Int32List(nTotal);

    while (wHead < wTail) {
      final cd = worklist[wHead++];

      // Mark all source states of transitions in cord `cd`.
      final cFirst = cords.first[cd];
      final cEnd = cords.end[cd];
      for (var i = cFirst; i < cEnd; i++) {
        blocks.mark(transFrom[cords.elements[i]]);
      }

      // Split every touched state block, recording newly carved smaller halves.
      var newBlockCount = 0;
      for (var i = 0; i < blocks.touchedCount; i++) {
        final b = blocks.touched[i];
        final bNew = blocks.splitSmallest(b);
        if (bNew != -1) {
          newBlocks[newBlockCount++] = bNew;
        }
      }
      blocks.touchedCount = 0;

      // For each newly carved state block, split all incoming cords.
      for (var ni = 0; ni < newBlockCount; ni++) {
        final bNew = newBlocks[ni];
        final bFirst = blocks.first[bNew];
        final bEnd = blocks.end[bNew];
        for (var i = bFirst; i < bEnd; i++) {
          final q = blocks.elements[i];
          final hStart = inHead[q];
          final hEnd = inHead[q + 1];
          for (var h = hStart; h < hEnd; h++) {
            cords.mark(inTrans[h]);
          }
        }
        for (var i = 0; i < cords.touchedCount; i++) {
          final touchedCord = cords.touched[i];
          final cdNew = cords.splitSmallest(touchedCord);
          if (cdNew != -1) {
            worklist[wTail++] = cdNew;
          }
        }
        cords.touchedCount = 0;
      }
    }
  }

  // 6. Deterministic canonical BFS renumbering from startStates.values.
  final blockCount = blocks.setCount;
  final blockToNewId = Int32List(blockCount)..fillRange(0, blockCount, -1);
  final bfsBlocks = <int>[];
  final bfsRepReachable = <int>[];

  int internBlock(int b) {
    var newId = blockToNewId[b];
    if (newId == -1) {
      newId = bfsBlocks.length;
      blockToNewId[b] = newId;
      bfsBlocks.add(b);
      bfsRepReachable.add(blocks.elements[blocks.first[b]]);
    }
    return newId;
  }

  final newStartOfInput = internBlock(
    blocks.setOf[oldToReachable[tdfa.startStates.startOfInput]],
  );
  final newAfterLineTerminator = internBlock(
    blocks.setOf[oldToReachable[tdfa.startStates.afterLineTerminator]],
  );
  final newAfterWord = internBlock(
    blocks.setOf[oldToReachable[tdfa.startStates.afterWord]],
  );
  final newAfterUnicodeIgnoreCaseWord = internBlock(
    blocks.setOf[oldToReachable[tdfa.startStates.afterUnicodeIgnoreCaseWord]],
  );
  final newAfterLeadSurrogate = internBlock(
    blocks.setOf[oldToReachable[tdfa.startStates.afterLeadSurrogate]],
  );
  final newAfterNonWord = internBlock(
    blocks.setOf[oldToReachable[tdfa.startStates.afterNonWord]],
  );

  var bfsCursor = 0;
  while (bfsCursor < bfsBlocks.length) {
    final repR = bfsRepReachable[bfsCursor++];
    final kept = sortedTransByReachable[repR];
    for (final t in kept) {
      final to = t.to;
      if (to != null) {
        internBlock(blocks.setOf[oldToReachable[to]]);
      }
    }
  }

  // 7. Build fresh states and compact tagCommands in deterministic traversal order.
  final newStateCount = bfsBlocks.length;
  final newTagCommands = <List<IrTagOp>>[const <IrTagOp>[]];
  final canonToCompactCmd = Int32List(canonTagCommands.length)
    ..fillRange(0, canonTagCommands.length, -1);
  canonToCompactCmd[0] = 0;

  int compactCmd(int oldCmdId) {
    final canonId = oldCmdToCanon[oldCmdId];
    var compactId = canonToCompactCmd[canonId];
    if (compactId == -1) {
      compactId = newTagCommands.length;
      canonToCompactCmd[canonId] = compactId;
      newTagCommands.add(List<IrTagOp>.unmodifiable(canonTagCommands[canonId]));
    }
    return compactId;
  }

  final newStates = List<TdfaState>.generate(newStateCount, (newId) {
    final repR = bfsRepReachable[newId];
    final repOld = oldStates[reachableOldIds[repR]];
    final finalCmd = repOld.acceptRule != null
        ? compactCmd(repOld.finalTagCmd)
        : 0;
    final eofCmd = repOld.eofAcceptRule != null
        ? compactCmd(repOld.eofTagCmd)
        : 0;

    final kept = sortedTransByReachable[repR];
    final newTransitions = <TdfaTransition>[
      for (final t in kept)
        TdfaTransition(
          classId: t.classId,
          to: t.to != null
              ? blockToNewId[blocks.setOf[oldToReachable[t.to!]]]
              : null,
          tagCmd: t.to != null ? compactCmd(t.tagCmd) : 0,
          lookaheadAcceptRule: t.lookaheadAcceptRule,
          lookaheadTagCmd: t.lookaheadAcceptRule != null
              ? compactCmd(t.lookaheadTagCmd)
              : 0,
        ),
    ];

    return TdfaState(
      id: newId,
      acceptRule: repOld.acceptRule,
      finalTagCmd: finalCmd,
      eofAcceptRule: repOld.eofAcceptRule,
      eofTagCmd: eofCmd,
      saveMarker: repOld.saveMarker,
      transitions: newTransitions,
    );
  });

  // 8. Remap fallthru and recompute needsMarker when fallbackAnalyzed.
  List<bool>? newFallthru;
  final oldFallthru = tdfa.fallthru;
  if (oldFallthru != null && oldFallthru.length == oldCount) {
    newFallthru = List<bool>.generate(newStateCount, (newId) {
      final repOldId = reachableOldIds[bfsRepReachable[newId]];
      final val = oldFallthru[repOldId];
      assert(() {
        final b = bfsBlocks[newId];
        for (var i = blocks.first[b]; i < blocks.end[b]; i++) {
          final memberOldId = reachableOldIds[blocks.elements[i]];
          if (oldFallthru[memberOldId] != val) {
            return false;
          }
        }
        return true;
      }(), 'Bisimilar states must share identical fallthru values');
      return val;
    });
  }

  final bool newNeedsMarker;
  if (tdfa.fallbackAnalyzed && newFallthru != null) {
    var nm = false;
    for (final s in newStates) {
      if (s.saveMarker) {
        nm = true;
        break;
      }
      for (final t in s.transitions) {
        if (t.lookaheadAcceptRule != null &&
            t.to != null &&
            newFallthru[t.to!]) {
          nm = true;
          break;
        }
      }
      if (nm) break;
    }
    newNeedsMarker = nm;
  } else {
    newNeedsMarker = tdfa.needsMarker || newStates.any((s) => s.saveMarker);
  }

  return Tdfa(
    unicode: tdfa.unicode,
    unicodeIgnoreCaseWordBoundary: tdfa.unicodeIgnoreCaseWordBoundary,
    matchPolicy: tdfa.matchPolicy,
    alphabet: tdfa.alphabet,
    rules: _cloneRules(tdfa.rules),
    startStates: TdfaStartStates(
      startOfInput: newStartOfInput,
      afterLineTerminator: newAfterLineTerminator,
      afterWord: newAfterWord,
      afterUnicodeIgnoreCaseWord: newAfterUnicodeIgnoreCaseWord,
      afterLeadSurrogate: newAfterLeadSurrogate,
      afterNonWord: newAfterNonWord,
    ),
    registerCount: tdfa.registerCount,
    outputRegisterCount: tdfa.outputRegisterCount,
    needsMarker: newNeedsMarker,
    fallbackAnalyzed: tdfa.fallbackAnalyzed,
    fallthru: newFallthru,
    tagCommands: newTagCommands,
    states: newStates,
  );
}

// ---------------------------------------------------------------------------
// Flat 6-Array Refinable Partition (Valmari-Lehtinen 2008 / 2012)
// ---------------------------------------------------------------------------

final class _RefinablePartition {
  _RefinablePartition._(int size, this.setCount)
    : elements = Int32List(size),
      loc = Int32List(size),
      setOf = Int32List(size),
      first = Int32List(size),
      end = Int32List(size),
      mid = Int32List(size),
      touched = Int32List(size);

  /// Linear `O(size)` counting-sort initializer from dense group IDs
  /// `0..groupCount-1`.
  factory _RefinablePartition.fromGroupIds(Int32List groupOf, int groupCount) {
    final size = groupOf.length;
    final p = _RefinablePartition._(size, groupCount);
    final counts = p.end;
    for (var e = 0; e < size; e++) {
      counts[groupOf[e]]++;
    }
    var offset = 0;
    for (var g = 0; g < groupCount; g++) {
      final c = counts[g];
      p.first[g] = offset;
      p.mid[g] = offset;
      offset += c;
      p.end[g] = offset;
    }
    for (var e = 0; e < size; e++) {
      final g = groupOf[e];
      final pos = p.mid[g]++;
      p.elements[pos] = e;
      p.loc[e] = pos;
      p.setOf[e] = g;
    }
    for (var g = 0; g < groupCount; g++) {
      p.mid[g] = p.first[g];
    }
    return p;
  }

  final Int32List elements;
  final Int32List loc;
  final Int32List setOf;
  final Int32List first;
  final Int32List end;
  final Int32List mid;
  final Int32List touched;
  int setCount;
  int touchedCount = 0;

  /// Marks element [e] inside its current block in `O(1)` time (idempotent).
  void mark(int e) {
    final s = setOf[e];
    final i = loc[e];
    final m = mid[s];
    if (i < m) return;
    if (m == first[s]) {
      touched[touchedCount++] = s;
    }
    if (i != m) {
      final other = elements[m];
      elements[i] = other;
      loc[other] = i;
      elements[m] = e;
      loc[e] = m;
    }
    mid[s] = m + 1;
  }

  /// Splits block [s] if partially marked, carving out the smaller half as a
  /// new block ID `sNew` and returning `sNew`, or `-1` if [s] was unmarked or
  /// completely marked.
  int splitSmallest(int s) {
    final f = first[s];
    final m = mid[s];
    final e = end[s];
    if (m == f || m == e) {
      mid[s] = f;
      return -1;
    }

    final markedLen = m - f;
    final unmarkedLen = e - m;
    final sNew = setCount++;

    if (markedLen <= unmarkedLen) {
      first[sNew] = f;
      end[sNew] = m;
      mid[sNew] = f;
      first[s] = m;
      mid[s] = m;
    } else {
      first[sNew] = m;
      end[sNew] = e;
      mid[sNew] = m;
      end[s] = m;
      mid[s] = f;
    }

    for (var i = first[sNew]; i < end[sNew]; i++) {
      setOf[elements[i]] = sNew;
    }
    return sNew;
  }
}

// ---------------------------------------------------------------------------
// Key Value Types & Normalization Helpers
// ---------------------------------------------------------------------------

@immutable
final class _StateInitKey {
  const _StateInitKey({
    required this.acceptRule,
    required this.finalTagCmd,
    required this.eofAcceptRule,
    required this.eofTagCmd,
    required this.saveMarker,
  });

  final int? acceptRule;
  final int finalTagCmd;
  final int? eofAcceptRule;
  final int eofTagCmd;
  final bool saveMarker;

  @override
  bool operator ==(Object other) =>
      other is _StateInitKey &&
      acceptRule == other.acceptRule &&
      finalTagCmd == other.finalTagCmd &&
      eofAcceptRule == other.eofAcceptRule &&
      eofTagCmd == other.eofTagCmd &&
      saveMarker == other.saveMarker;

  @override
  int get hashCode => Object.hash(
    acceptRule,
    finalTagCmd,
    eofAcceptRule,
    eofTagCmd,
    saveMarker,
  );
}

@immutable
final class _TransLabelKey {
  const _TransLabelKey({
    required this.classId,
    required this.tagCmd,
    required this.lookaheadAcceptRule,
    required this.lookaheadTagCmd,
  });

  final int classId;
  final int tagCmd;
  final int? lookaheadAcceptRule;
  final int lookaheadTagCmd;

  @override
  bool operator ==(Object other) =>
      other is _TransLabelKey &&
      classId == other.classId &&
      tagCmd == other.tagCmd &&
      lookaheadAcceptRule == other.lookaheadAcceptRule &&
      lookaheadTagCmd == other.lookaheadTagCmd;

  @override
  int get hashCode =>
      Object.hash(classId, tagCmd, lookaheadAcceptRule, lookaheadTagCmd);
}

@immutable
final class _CordInitKey {
  const _CordInitKey(this.labelId, this.targetBlock);

  final int labelId;
  final int targetBlock;

  @override
  bool operator ==(Object other) =>
      other is _CordInitKey &&
      labelId == other.labelId &&
      targetBlock == other.targetBlock;

  @override
  int get hashCode => Object.hash(labelId, targetBlock);
}

@immutable
final class _TagCmdKey {
  _TagCmdKey(this.ops) : _hash = Object.hashAll(ops);

  final List<IrTagOp> ops;
  final int _hash;

  @override
  bool operator ==(Object other) {
    if (identical(this, other)) return true;
    if (other is! _TagCmdKey || ops.length != other.ops.length) return false;
    for (var i = 0; i < ops.length; i++) {
      if (ops[i] != other.ops[i]) return false;
    }
    return true;
  }

  @override
  int get hashCode => _hash;
}

(Int32List, List<List<IrTagOp>>) _canonicalizeTagCommands(
  List<List<IrTagOp>> commands,
) {
  final oldToCanon = Int32List(commands.length);
  final canon = <List<IrTagOp>>[const <IrTagOp>[]];
  final intern = <_TagCmdKey, int>{};

  for (var i = 0; i < commands.length; i++) {
    final ops = commands[i];
    if (ops.isEmpty) {
      oldToCanon[i] = 0;
      continue;
    }
    final key = _TagCmdKey(ops);
    var id = intern[key];
    if (id == null) {
      id = canon.length;
      intern[key] = id;
      canon.add(ops);
    }
    oldToCanon[i] = id;
  }

  return (oldToCanon, canon);
}

List<TdfaTransition> _normalizedSortedTransitions(
  List<TdfaTransition> transitions,
) {
  var hasPureDead = false;
  var isSorted = true;
  var prevClass = -1;
  for (var i = 0; i < transitions.length; i++) {
    final t = transitions[i];
    if (t.to == null && t.lookaheadAcceptRule == null) {
      hasPureDead = true;
    }
    if (t.classId < prevClass) {
      isSorted = false;
    }
    prevClass = t.classId;
  }
  if (!hasPureDead && isSorted) {
    return transitions;
  }
  final kept = <TdfaTransition>[
    for (final t in transitions)
      if (t.to != null || t.lookaheadAcceptRule != null) t,
  ];
  if (!isSorted) {
    kept.sort((a, b) => a.classId.compareTo(b.classId));
  }
  return kept;
}

List<TdfaRule> _cloneRules(List<TdfaRule> rules) => <TdfaRule>[
  for (final r in rules)
    TdfaRule(
      id: r.id,
      name: r.name,
      matchEndReg: r.matchEndReg,
      captures: <TdfaCapture>[
        for (final c in r.captures)
          TdfaCapture(
            group: c.group,
            name: c.name,
            startReg: c.startReg,
            endReg: c.endReg,
          ),
      ],
    ),
];
