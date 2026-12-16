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

import '../annotations.dart';
import 'determinize.dart';
import 'fallback.dart';
import 'ir.dart';
import 'minimize.dart';

/// Performs Pass 8 execution-exact 5-block CFG tag register allocation on
/// [tdfa], optionally followed by post-allocation Valmari-Lehtinen
/// re-minimization when [minimizeAfter] is `true`.
///
/// Pipeline stages:
/// 1. Builds the 5-block CFG (`entryBB`, `eofBB` [omitted from `entryBB` when
///    `effectiveSaveMarker[s] == true` per Decision #4], `deadExitBB`,
///    `lookaheadBB -> transBB`, `transBB -> entryBB`) matching
///    `interpretScannerIr` 1-to-1.
/// 2. Propagates forward fallback register protection across `fallthru`
///    subgraphs (Decision #5 aware, covering `entryBB`, `eofBB`, `deadExitBB`,
///    live and dead `lookaheadBB`, and `transBB` for both `saveMarker` and
///    lookahead fallbacks).
/// 3. Runs `Uint32List` worklist backward `USE` liveness + iterative dead-code
///    elimination (DCE) until convergence (preserving any direct/synthetic
///    clobbering write to a protected fallback register when `!useEffectiveEnd`).
/// 4. Constructs the symmetric interference matrix (including same-rule
///    `OutRegs` cliques, sequential copy chains, swap cycles, and uninitialized
///    `-1` live-ins).
/// 5. Performs deterministic union-find copy coalescing + Welsh-Powell greedy
///    coloring, keeping all `rules[*].outputRegisters` active.
/// 6. Rewrites commands, drops `Copy(p, p)` no-ops, deduplicates `tagCommands`
///    (`tagCommands[0] == []`), synchronizes `eofTagCmd = finalTagCmd` whenever
///    `acceptRule != null`, and optionally calls [minimizeTdfa].
///
/// Strictly non-mutating: returns a fresh [Tdfa] without modifying [tdfa].
Tdfa allocateRegisters(Tdfa tdfa, {required bool minimizeAfter}) {
  if (tdfa.registerCount == 0) {
    final cloned = _cloneZeroRegTdfa(tdfa);
    return minimizeAfter ? minimizeTdfa(cloned) : cloned;
  }
  final allocated = _RegAllocator(tdfa).allocate();
  return minimizeAfter ? minimizeTdfa(allocated) : allocated;
}

// ---------------------------------------------------------------------------
// Execution-Exact 5-Block CFG Register Allocator
// ---------------------------------------------------------------------------

final class _CfgBlock {
  _CfgBlock({required this.id, required this.ops, this.useRule});

  final int id;
  List<IrTagOp> ops;
  final int? useRule;
  final List<int> succs = <int>[];
}

final class _RegAllocator {
  _RegAllocator(this.tdfa)
    : regCount = tdfa.registerCount,
      words = (tdfa.registerCount + 31) >> 5;

  final Tdfa tdfa;
  final int regCount;
  final int words;

  final List<_CfgBlock> _blocks = <_CfgBlock>[];

  Tdfa allocate() {
    final states = tdfa.states;
    final stateCount = states.length;
    final rules = tdfa.rules;
    final tagCommands = tdfa.tagCommands;
    final nonEofClassCount = tdfa.alphabet.classCount - 1;

    // 1. Reachability from startStates.values and normalized transitions.
    final reachable = List<bool>.filled(stateCount, false);
    final sortedTrans = List<List<TdfaTransition>?>.filled(stateCount, null);
    final reachQueue = <int>[];

    for (final startId in tdfa.startStates.values) {
      if (!reachable[startId]) {
        reachable[startId] = true;
        reachQueue.add(startId);
      }
    }
    var rCursor = 0;
    while (rCursor < reachQueue.length) {
      final sId = reachQueue[rCursor++];
      final kept = _normalizedSortedTransitions(states[sId].transitions);
      sortedTrans[sId] = kept;
      for (final t in kept) {
        final to = t.to;
        if (to != null && !reachable[to]) {
          reachable[to] = true;
          reachQueue.add(to);
        }
      }
    }

    // 2. Effective saveMarker and fallthru (matching Tdfa.toScannerIr() when
    //    called pre-Pass 6).
    final effectiveSaveMarker = List<bool>.filled(stateCount, false);
    for (var sId = 0; sId < stateCount; sId++) {
      if (!reachable[sId]) continue;
      final s = states[sId];
      if (tdfa.fallbackAnalyzed) {
        effectiveSaveMarker[sId] = s.saveMarker;
      } else {
        effectiveSaveMarker[sId] =
            s.acceptRule != null && sortedTrans[sId]!.any((t) => t.to != null);
      }
    }

    final List<bool> fallthru;
    if (tdfa.fallbackAnalyzed &&
        tdfa.fallthru != null &&
        tdfa.fallthru!.length == stateCount) {
      fallthru = tdfa.fallthru!;
    } else {
      fallthru = computeFallthru(tdfa);
    }

    // 3. Build 5-block CFG mapped 1-to-1 to interpretScannerIr.
    final entryBbOf = Int32List(stateCount)..fillRange(0, stateCount, -1);
    final eofBbOf = Int32List(stateCount)..fillRange(0, stateCount, -1);
    final deadExitBbOf = Int32List(stateCount)..fillRange(0, stateCount, -1);
    final laBbOf = List<Int32List?>.filled(stateCount, null);
    final transBbOf = List<Int32List?>.filled(stateCount, null);

    // Pass 3a: Allocate entryBB for every reachable state first so transBB
    // edges can target entryBbOf[t.to!] directly.
    for (var sId = 0; sId < stateCount; sId++) {
      if (!reachable[sId]) continue;
      final s = states[sId];
      final entryOps = effectiveSaveMarker[sId]
          ? List<IrTagOp>.of(tagCommands[s.finalTagCmd])
          : <IrTagOp>[];
      final entryBlock = _addBlock(
        entryOps,
        useRule: effectiveSaveMarker[sId] ? s.acceptRule : null,
      );
      entryBbOf[sId] = entryBlock.id;
    }

    // Pass 3b: Allocate eofBB, deadExitBB, lookaheadBB, transBB and wire edges.
    for (var sId = 0; sId < stateCount; sId++) {
      if (!reachable[sId]) continue;
      final s = states[sId];
      final entryBlock = _blocks[entryBbOf[sId]];
      final kept = sortedTrans[sId]!;
      final hasDeadNonLaClass = kept.length < nonEofClassCount;

      // Decision #4: omit entryBB(s) -> eofBB(s) when effectiveSaveMarker[s].
      if (!effectiveSaveMarker[sId] && s.eofAcceptRule != null) {
        final eofBlock = _addBlock(
          List<IrTagOp>.of(tagCommands[s.eofTagCmd]),
          useRule: s.eofAcceptRule,
        );
        eofBbOf[sId] = eofBlock.id;
        entryBlock.succs.add(eofBlock.id);
      }

      if (!effectiveSaveMarker[sId] &&
          s.acceptRule != null &&
          hasDeadNonLaClass) {
        final deadBlock = _addBlock(
          List<IrTagOp>.of(tagCommands[s.finalTagCmd]),
          useRule: s.acceptRule,
        );
        deadExitBbOf[sId] = deadBlock.id;
        entryBlock.succs.add(deadBlock.id);
      }

      final laIds = Int32List(kept.length)..fillRange(0, kept.length, -1);
      final trIds = Int32List(kept.length)..fillRange(0, kept.length, -1);
      laBbOf[sId] = laIds;
      transBbOf[sId] = trIds;

      for (var ti = 0; ti < kept.length; ti++) {
        final t = kept[ti];
        _CfgBlock? transBlock;
        if (t.to != null) {
          transBlock = _addBlock(List<IrTagOp>.of(tagCommands[t.tagCmd]));
          transBlock.succs.add(entryBbOf[t.to!]);
          trIds[ti] = transBlock.id;
        }

        if (t.lookaheadAcceptRule != null) {
          final laBlock = _addBlock(
            List<IrTagOp>.of(tagCommands[t.lookaheadTagCmd]),
            useRule: t.lookaheadAcceptRule,
          );
          if (transBlock != null) {
            laBlock.succs.add(transBlock.id);
          }
          laIds[ti] = laBlock.id;
          entryBlock.succs.add(laBlock.id);
        } else if (transBlock != null) {
          entryBlock.succs.add(transBlock.id);
        }
      }
    }

    final blockCount = _blocks.length;

    // Precompute per-rule OutRegs bitsets and per-block USE bitsets.
    final ruleOutBits = Uint32List(rules.length * words);
    for (var r = 0; r < rules.length; r++) {
      final offset = r * words;
      for (final reg in rules[r].outputRegisters) {
        _setBit(ruleOutBits, offset, reg);
      }
    }

    final blockUse = Uint32List(blockCount * words);
    for (var b = 0; b < blockCount; b++) {
      final r = _blocks[b].useRule;
      if (r != null) {
        _orRowInto(blockUse, b * words, ruleOutBits, r * words, words);
      }
    }

    // Build flat CSR predecessor lists for worklist backward liveness.
    final predDegree = Int32List(blockCount);
    var totalCfgEdges = 0;
    for (var b = 0; b < blockCount; b++) {
      final succs = _blocks[b].succs;
      totalCfgEdges += succs.length;
      for (var i = 0; i < succs.length; i++) {
        predDegree[succs[i]]++;
      }
    }
    final predHead = Int32List(blockCount + 1);
    for (var b = 0; b < blockCount; b++) {
      predHead[b + 1] = predHead[b] + predDegree[b];
    }
    final predWrite = Int32List.fromList(predHead);
    final predBlocks = Int32List(totalCfgEdges);
    for (var b = 0; b < blockCount; b++) {
      final succs = _blocks[b].succs;
      for (var i = 0; i < succs.length; i++) {
        final s = succs[i];
        predBlocks[predWrite[s]++] = b;
      }
    }

    // 4. Forward fallback register protection (BEFORE DCE and interference).
    final useEffectiveEnd =
        tdfa.matchPolicy == MatchPolicy.longestMatch &&
        rules.any((r) => r.matchEndReg != null);

    final protectedState = Uint32List(stateCount * words);
    final protectedBlock = Uint32List(blockCount * words);
    final inProtQueue = List<bool>.filled(stateCount, false);
    final protQueue = <int>[];

    // Seed from state-level saveMarker fallbacks and transition lookahead fallbacks.
    for (var sId = 0; sId < stateCount; sId++) {
      if (!reachable[sId]) continue;
      final s = states[sId];
      final kept = sortedTrans[sId]!;
      final laIds = laBbOf[sId]!;
      final trIds = transBbOf[sId]!;

      if (effectiveSaveMarker[sId]) {
        final r = s.acceptRule!;
        final rOff = r * words;
        for (var ti = 0; ti < kept.length; ti++) {
          final t = kept[ti];
          final laRule = t.lookaheadAcceptRule;
          // At the same position `pos`, a lookaheadAcceptRule overrides `r`
          // unconditionally iff !useEffectiveEnd or
          // (rules[laRule].matchEndReg == null && laRule <= r).
          final laOverrides =
              laRule != null &&
              (!useEffectiveEnd ||
                  (rules[laRule].matchEndReg == null && laRule <= r));
          if (laOverrides) continue;

          if (laRule != null) {
            _orRowInto(
              protectedBlock,
              laIds[ti] * words,
              ruleOutBits,
              rOff,
              words,
            );
          }

          final to = t.to;
          if (to != null && fallthru[to]) {
            _orRowInto(
              protectedBlock,
              trIds[ti] * words,
              ruleOutBits,
              rOff,
              words,
            );
            if (_orRowChanged(
                  protectedState,
                  to * words,
                  ruleOutBits,
                  rOff,
                  words,
                ) &&
                !inProtQueue[to]) {
              inProtQueue[to] = true;
              protQueue.add(to);
            }
          }
        }
      }

      for (var ti = 0; ti < kept.length; ti++) {
        final t = kept[ti];
        final laRule = t.lookaheadAcceptRule;
        final to = t.to;
        if (laRule != null && to != null && fallthru[to]) {
          final rOff = laRule * words;
          _orRowInto(
            protectedBlock,
            trIds[ti] * words,
            ruleOutBits,
            rOff,
            words,
          );
          if (_orRowChanged(
                protectedState,
                to * words,
                ruleOutBits,
                rOff,
                words,
              ) &&
              !inProtQueue[to]) {
            inProtQueue[to] = true;
            protQueue.add(to);
          }
        }
      }
    }

    // Forward worklist fixpoint across fallthru subgraphs.
    var pCursor = 0;
    while (pCursor < protQueue.length) {
      final q = protQueue[pCursor++];
      inProtQueue[q] = false;
      final qOff = q * words;

      if (effectiveSaveMarker[q]) {
        _orRowInto(
          protectedBlock,
          entryBbOf[q] * words,
          protectedState,
          qOff,
          words,
        );
      }
      if (eofBbOf[q] != -1) {
        _orRowInto(
          protectedBlock,
          eofBbOf[q] * words,
          protectedState,
          qOff,
          words,
        );
      }
      if (deadExitBbOf[q] != -1) {
        _orRowInto(
          protectedBlock,
          deadExitBbOf[q] * words,
          protectedState,
          qOff,
          words,
        );
      }

      final kept = sortedTrans[q]!;
      final laIds = laBbOf[q]!;
      final trIds = transBbOf[q]!;

      for (var ti = 0; ti < kept.length; ti++) {
        final t = kept[ti];
        final laRule = t.lookaheadAcceptRule;
        final overrides =
            laRule != null &&
            (!useEffectiveEnd || rules[laRule].matchEndReg == null);
        if (overrides) continue;

        // Protect both live and dead (t.to == null) lookahead arcs.
        if (laRule != null) {
          _orRowInto(
            protectedBlock,
            laIds[ti] * words,
            protectedState,
            qOff,
            words,
          );
        }

        final to = t.to;
        if (to == null || !fallthru[to]) continue;

        _orRowInto(
          protectedBlock,
          trIds[ti] * words,
          protectedState,
          qOff,
          words,
        );
        if (_orRowChanged(
              protectedState,
              to * words,
              protectedState,
              qOff,
              words,
            ) &&
            !inProtQueue[to]) {
          inProtQueue[to] = true;
          protQueue.add(to);
        }
      }
    }

    if (!useEffectiveEnd) {
      // Preserve any direct/synthetic TDFA write to a protected fallback
      // register as live-out of its block so DCE cannot drop a side-effect
      // observable upon fallback. Zero impact on compiler-generated TDFAs
      // (whose fallthru transitions never write OutRegs).
      for (var b = 0; b < blockCount; b++) {
        final ops = _blocks[b].ops;
        if (ops.isEmpty) continue;
        final bOff = b * words;
        for (var i = 0; i < ops.length; i++) {
          final dst = ops[i].dst;
          if (_hasBit(protectedBlock, bOff, dst)) {
            _setBit(blockUse, bOff, dst);
          }
        }
      }
    }

    // 5. Backward USE liveness + iterative DCE until convergence.
    final liveIn = Uint32List(blockCount * words);
    final liveOut = Uint32List(blockCount * words);
    final scratch = Uint32List(words);
    final inWorklist = List<bool>.filled(blockCount, false);
    final worklist = <int>[];

    void runLiveness() {
      liveIn.fillRange(0, liveIn.length, 0);
      liveOut.fillRange(0, liveOut.length, 0);
      worklist.clear();
      for (var b = blockCount - 1; b >= 0; b--) {
        inWorklist[b] = true;
        worklist.add(b);
      }
      var cursor = 0;
      while (cursor < worklist.length) {
        final b = worklist[cursor++];
        inWorklist[b] = false;
        final bOff = b * words;

        // liveOut[b] = use[b] U (U_{c in succ(b)} liveIn[c])
        for (var w = 0; w < words; w++) {
          liveOut[bOff + w] = blockUse[bOff + w];
        }
        final succs = _blocks[b].succs;
        for (var i = 0; i < succs.length; i++) {
          _orRowInto(liveOut, bOff, liveIn, succs[i] * words, words);
        }

        // Walk ops backward from liveOut[b] into scratch.
        for (var w = 0; w < words; w++) {
          scratch[w] = liveOut[bOff + w];
        }
        final ops = _blocks[b].ops;
        for (var i = ops.length - 1; i >= 0; i--) {
          final op = ops[i];
          switch (op.op) {
            case IrTagOpKind.setPos:
            case IrTagOpKind.setNeg:
              _clearBit(scratch, 0, op.dst);
            case IrTagOpKind.copy:
              final dstLive = _hasBit(scratch, 0, op.dst);
              _clearBit(scratch, 0, op.dst);
              if (dstLive) {
                _setBit(scratch, 0, op.src!);
              }
          }
        }

        var changed = false;
        for (var w = 0; w < words; w++) {
          if (liveIn[bOff + w] != scratch[w]) {
            liveIn[bOff + w] = scratch[w];
            changed = true;
          }
        }
        if (changed) {
          final pStart = predHead[b];
          final pEnd = predHead[b + 1];
          for (var p = pStart; p < pEnd; p++) {
            final pred = predBlocks[p];
            if (!inWorklist[pred]) {
              inWorklist[pred] = true;
              worklist.add(pred);
            }
          }
        }
      }
    }

    while (true) {
      runLiveness();
      var removedAny = false;
      for (var b = 0; b < blockCount; b++) {
        final ops = _blocks[b].ops;
        if (ops.isEmpty) continue;
        final bOff = b * words;
        for (var w = 0; w < words; w++) {
          scratch[w] = liveOut[bOff + w];
        }
        final survivingRev = <IrTagOp>[];
        for (var i = ops.length - 1; i >= 0; i--) {
          final op = ops[i];
          switch (op.op) {
            case IrTagOpKind.setPos:
            case IrTagOpKind.setNeg:
              if (_hasBit(scratch, 0, op.dst)) {
                survivingRev.add(op);
                _clearBit(scratch, 0, op.dst);
              } else {
                removedAny = true;
              }
            case IrTagOpKind.copy:
              final dst = op.dst;
              final src = op.src!;
              if (dst != src && _hasBit(scratch, 0, dst)) {
                survivingRev.add(op);
                _clearBit(scratch, 0, dst);
                _setBit(scratch, 0, src);
              } else {
                removedAny = true;
              }
          }
        }
        if (survivingRev.length != ops.length) {
          _blocks[b].ops = survivingRev.reversed.toList(growable: false);
        }
      }
      if (!removedAny) break;
    }

    // 6. Symmetric interference matrix (strictly zero diagonal).
    final interf = Uint32List(regCount * words);

    void addInterf(int a, int b) {
      if (a == b) return;
      _setBit(interf, a * words, b);
      _setBit(interf, b * words, a);
    }

    // Same-rule OutRegs cliques (including shadowed rules).
    for (final rule in rules) {
      final outRegs = rule.outputRegisters;
      for (var i = 0; i < outRegs.length; i++) {
        for (var j = i + 1; j < outRegs.length; j++) {
          addInterf(outRegs[i], outRegs[j]);
        }
      }
    }

    // Per-block backward instruction walk preserving copy chains & swap cycles.
    for (var b = 0; b < blockCount; b++) {
      final ops = _blocks[b].ops;
      if (ops.isEmpty) continue;
      final bOff = b * words;
      for (var w = 0; w < words; w++) {
        scratch[w] = liveOut[bOff + w];
      }
      for (var i = ops.length - 1; i >= 0; i--) {
        final op = ops[i];
        final d = op.dst;
        final isCopy = op.op == IrTagOpKind.copy;
        final s = op.src;

        for (var w = 0; w < words; w++) {
          var mask = scratch[w] | protectedBlock[bOff + w];
          for (var bit = 0; mask != 0; bit++, mask >>>= 1) {
            if ((mask & 1) != 0) {
              final v = (w << 5) + bit;
              if (v != d && !(isCopy && v == s)) {
                addInterf(d, v);
              }
            }
          }
        }

        _clearBit(scratch, 0, d);
        if (isCopy) {
          _setBit(scratch, 0, s!);
        }
      }
    }

    // 7. Pass A: Deterministic union-find copy coalescing.
    final copyCounts = <_RegPair, int>{};
    for (var b = 0; b < blockCount; b++) {
      final ops = _blocks[b].ops;
      for (var i = 0; i < ops.length; i++) {
        final op = ops[i];
        if (op.op == IrTagOpKind.copy) {
          final a = op.dst;
          final c = op.src!;
          if (a == c) continue;
          final pair = a < c ? _RegPair(a, c) : _RegPair(c, a);
          copyCounts[pair] = (copyCounts[pair] ?? 0) + 1;
        }
      }
    }

    final parent = Int32List(regCount);
    for (var v = 0; v < regCount; v++) {
      parent[v] = v;
    }

    int find(int x) {
      var r = x;
      while (parent[r] != r) {
        r = parent[r];
      }
      var cur = x;
      while (cur != r) {
        final next = parent[cur];
        parent[cur] = r;
        cur = next;
      }
      return r;
    }

    if (copyCounts.isNotEmpty) {
      final sortedPairs = copyCounts.entries.toList(growable: false)
        ..sort((a, b) {
          final cmp = b.value.compareTo(a.value);
          if (cmp != 0) return cmp;
          final c1 = a.key.u.compareTo(b.key.u);
          if (c1 != 0) return c1;
          return a.key.v.compareTo(b.key.v);
        });

      for (final entry in sortedPairs) {
        final rx = find(entry.key.u);
        final ry = find(entry.key.v);
        if (rx == ry || _hasBit(interf, rx * words, ry)) {
          continue;
        }
        final root = rx < ry ? rx : ry;
        final merged = rx < ry ? ry : rx;
        parent[merged] = root;

        // Symmetric representative interference update.
        final mergedOff = merged * words;
        for (var w = 0; w < words; w++) {
          var mask = interf[mergedOff + w];
          for (var bit = 0; mask != 0; bit++, mask >>>= 1) {
            if ((mask & 1) != 0) {
              final z = (w << 5) + bit;
              final rz = find(z);
              if (rz != root) {
                addInterf(root, rz);
              }
            }
          }
        }
      }
    }

    // 8. Pass B: Active-register retention + Welsh-Powell greedy coloring.
    final isActive = List<bool>.filled(regCount, false);
    for (final rule in rules) {
      for (final reg in rule.outputRegisters) {
        isActive[reg] = true;
      }
    }
    for (var b = 0; b < blockCount; b++) {
      final ops = _blocks[b].ops;
      for (var i = 0; i < ops.length; i++) {
        final op = ops[i];
        isActive[op.dst] = true;
        if (op.src != null) {
          isActive[op.src!] = true;
        }
      }
    }

    final activeRepSeen = List<bool>.filled(regCount, false);
    final activeReps = <int>[];
    for (var v = 0; v < regCount; v++) {
      if (!isActive[v]) continue;
      final rep = find(v);
      if (!activeRepSeen[rep]) {
        activeRepSeen[rep] = true;
        activeReps.add(rep);
      }
    }

    final colorOfRep = Int32List(regCount)..fillRange(0, regCount, -1);
    var newRegisterCount = 0;

    if (activeReps.isNotEmpty) {
      final degree = Int32List(regCount);
      for (var i = 0; i < activeReps.length; i++) {
        final rep = activeReps[i];
        final repOff = rep * words;
        var deg = 0;
        for (var j = 0; j < activeReps.length; j++) {
          if (i == j) continue;
          if (_hasBit(interf, repOff, activeReps[j])) {
            deg++;
          }
        }
        degree[rep] = deg;
      }

      activeReps.sort((a, b) {
        final cmp = degree[b].compareTo(degree[a]);
        return cmp != 0 ? cmp : a.compareTo(b);
      });

      final usedColorStamp = Int32List(activeReps.length);
      var stamp = 0;

      for (var i = 0; i < activeReps.length; i++) {
        final rep = activeReps[i];
        final repOff = rep * words;
        stamp++;
        for (var j = 0; j < activeReps.length; j++) {
          final other = activeReps[j];
          final c = colorOfRep[other];
          if (c >= 0 && _hasBit(interf, repOff, other)) {
            usedColorStamp[c] = stamp;
          }
        }
        var color = 0;
        while (usedColorStamp[color] == stamp) {
          color++;
        }
        colorOfRep[rep] = color;
        if (color + 1 > newRegisterCount) {
          newRegisterCount = color + 1;
        }
      }
    }

    final physReg = Int32List(regCount)..fillRange(0, regCount, -1);
    for (var v = 0; v < regCount; v++) {
      if (isActive[v]) {
        physReg[v] = colorOfRep[find(v)];
      }
    }

    // 9. Rewrite ops, drop Copy(p, p), deduplicate tagCommands, rebuild Tdfa.
    final newTagCommands = <List<IrTagOp>>[const <IrTagOp>[]];
    final cmdIntern = <_TagCmdKey, int>{};

    int internRewrittenOps(List<IrTagOp> ops) {
      if (ops.isEmpty) return 0;
      final rewritten = <IrTagOp>[];
      for (var i = 0; i < ops.length; i++) {
        final op = ops[i];
        switch (op.op) {
          case IrTagOpKind.setPos:
            rewritten.add(IrTagOp.setPos(physReg[op.dst]));
          case IrTagOpKind.setNeg:
            rewritten.add(IrTagOp.setNeg(physReg[op.dst]));
          case IrTagOpKind.copy:
            final pd = physReg[op.dst];
            final ps = physReg[op.src!];
            if (pd != ps) {
              rewritten.add(IrTagOp.copy(dst: pd, src: ps));
            }
        }
      }
      if (rewritten.isEmpty) return 0;
      final key = _TagCmdKey(rewritten);
      var id = cmdIntern[key];
      if (id == null) {
        id = newTagCommands.length;
        cmdIntern[key] = id;
        newTagCommands.add(List<IrTagOp>.unmodifiable(rewritten));
      }
      return id;
    }

    final blockCmdId = Int32List(blockCount);
    for (var b = 0; b < blockCount; b++) {
      blockCmdId[b] = internRewrittenOps(_blocks[b].ops);
    }

    final newRules = <TdfaRule>[
      for (final r in rules)
        TdfaRule(
          id: r.id,
          name: r.name,
          matchEndReg: r.matchEndReg != null ? physReg[r.matchEndReg!] : null,
          captures: <TdfaCapture>[
            for (final c in r.captures)
              TdfaCapture(
                group: c.group,
                name: c.name,
                startReg: physReg[c.startReg],
                endReg: physReg[c.endReg],
              ),
          ],
        ),
    ];

    final newStates = List<TdfaState>.generate(stateCount, (sId) {
      final s = states[sId];
      if (!reachable[sId]) {
        final kept = _normalizedSortedTransitions(s.transitions);
        return TdfaState(
          id: s.id,
          acceptRule: s.acceptRule,
          finalTagCmd: 0,
          eofAcceptRule: s.eofAcceptRule,
          eofTagCmd: 0,
          saveMarker: s.saveMarker,
          transitions: <TdfaTransition>[
            for (final t in kept)
              TdfaTransition(
                classId: t.classId,
                to: t.to,
                tagCmd: 0,
                lookaheadAcceptRule: t.lookaheadAcceptRule,
                lookaheadTagCmd: 0,
              ),
          ],
        );
      }

      var finalCmd = 0;
      var eofCmd = 0;
      if (s.acceptRule != null) {
        if (effectiveSaveMarker[sId]) {
          finalCmd = blockCmdId[entryBbOf[sId]];
        } else if (eofBbOf[sId] != -1) {
          finalCmd = blockCmdId[eofBbOf[sId]];
        } else if (deadExitBbOf[sId] != -1) {
          finalCmd = blockCmdId[deadExitBbOf[sId]];
        }
        // Invariant ir.dart:876-883: acceptRule != null => eofTagCmd == finalTagCmd.
        eofCmd = s.eofAcceptRule != null ? finalCmd : 0;
      } else if (s.eofAcceptRule != null && eofBbOf[sId] != -1) {
        eofCmd = blockCmdId[eofBbOf[sId]];
      }

      final kept = sortedTrans[sId]!;
      final laIds = laBbOf[sId]!;
      final trIds = transBbOf[sId]!;

      return TdfaState(
        id: s.id,
        acceptRule: s.acceptRule,
        finalTagCmd: finalCmd,
        eofAcceptRule: s.eofAcceptRule,
        eofTagCmd: eofCmd,
        saveMarker: s.saveMarker,
        transitions: <TdfaTransition>[
          for (var ti = 0; ti < kept.length; ti++)
            TdfaTransition(
              classId: kept[ti].classId,
              to: kept[ti].to,
              tagCmd: trIds[ti] != -1 ? blockCmdId[trIds[ti]] : 0,
              lookaheadAcceptRule: kept[ti].lookaheadAcceptRule,
              lookaheadTagCmd: laIds[ti] != -1 ? blockCmdId[laIds[ti]] : 0,
            ),
        ],
      );
    });

    return Tdfa(
      unicode: tdfa.unicode,
      unicodeIgnoreCaseWordBoundary: tdfa.unicodeIgnoreCaseWordBoundary,
      matchPolicy: tdfa.matchPolicy,
      alphabet: tdfa.alphabet,
      rules: newRules,
      startStates: TdfaStartStates(
        startOfInput: tdfa.startStates.startOfInput,
        afterLineTerminator: tdfa.startStates.afterLineTerminator,
        afterWord: tdfa.startStates.afterWord,
        afterUnicodeIgnoreCaseWord: tdfa.startStates.afterUnicodeIgnoreCaseWord,
        afterLeadSurrogate: tdfa.startStates.afterLeadSurrogate,
        afterNonWord: tdfa.startStates.afterNonWord,
      ),
      registerCount: newRegisterCount,
      outputRegisterCount: newRegisterCount < tdfa.outputRegisterCount
          ? newRegisterCount
          : tdfa.outputRegisterCount,
      needsMarker: tdfa.needsMarker,
      fallbackAnalyzed: tdfa.fallbackAnalyzed,
      fallthru: tdfa.fallthru != null ? List<bool>.of(tdfa.fallthru!) : null,
      tagCommands: newTagCommands,
      states: newStates,
    );
  }

  _CfgBlock _addBlock(List<IrTagOp> ops, {int? useRule}) {
    final block = _CfgBlock(id: _blocks.length, ops: ops, useRule: useRule);
    _blocks.add(block);
    return block;
  }
}

// ---------------------------------------------------------------------------
// Bitset, Cloning & Deduplication Helpers
// ---------------------------------------------------------------------------

void _setBit(Uint32List bits, int rowOffset, int index) {
  bits[rowOffset + (index >> 5)] |= 1 << (index & 31);
}

void _clearBit(Uint32List bits, int rowOffset, int index) {
  bits[rowOffset + (index >> 5)] &= ~(1 << (index & 31));
}

bool _hasBit(Uint32List bits, int rowOffset, int index) =>
    ((bits[rowOffset + (index >> 5)] >>> (index & 31)) & 1) != 0;

void _orRowInto(
  Uint32List dst,
  int dstOffset,
  Uint32List src,
  int srcOffset,
  int words,
) {
  for (var w = 0; w < words; w++) {
    dst[dstOffset + w] |= src[srcOffset + w];
  }
}

bool _orRowChanged(
  Uint32List dst,
  int dstOffset,
  Uint32List src,
  int srcOffset,
  int words,
) {
  var changed = false;
  for (var w = 0; w < words; w++) {
    final oldVal = dst[dstOffset + w];
    final newVal = oldVal | src[srcOffset + w];
    if (newVal != oldVal) {
      dst[dstOffset + w] = newVal;
      changed = true;
    }
  }
  return changed;
}

@immutable
final class _RegPair {
  const _RegPair(this.u, this.v);

  final int u;
  final int v;

  @override
  bool operator ==(Object other) =>
      other is _RegPair && u == other.u && v == other.v;

  @override
  int get hashCode => Object.hash(u, v);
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

Tdfa _cloneZeroRegTdfa(Tdfa tdfa) => Tdfa(
  unicode: tdfa.unicode,
  unicodeIgnoreCaseWordBoundary: tdfa.unicodeIgnoreCaseWordBoundary,
  matchPolicy: tdfa.matchPolicy,
  alphabet: tdfa.alphabet,
  rules: <TdfaRule>[
    for (final r in tdfa.rules)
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
  ],
  startStates: TdfaStartStates(
    startOfInput: tdfa.startStates.startOfInput,
    afterLineTerminator: tdfa.startStates.afterLineTerminator,
    afterWord: tdfa.startStates.afterWord,
    afterUnicodeIgnoreCaseWord: tdfa.startStates.afterUnicodeIgnoreCaseWord,
    afterLeadSurrogate: tdfa.startStates.afterLeadSurrogate,
    afterNonWord: tdfa.startStates.afterNonWord,
  ),
  registerCount: 0,
  outputRegisterCount: 0,
  needsMarker: tdfa.needsMarker,
  fallbackAnalyzed: tdfa.fallbackAnalyzed,
  fallthru: tdfa.fallthru != null ? List<bool>.of(tdfa.fallthru!) : null,
  tagCommands: <List<IrTagOp>>[const <IrTagOp>[]],
  states: <TdfaState>[
    for (final s in tdfa.states)
      TdfaState(
        id: s.id,
        acceptRule: s.acceptRule,
        finalTagCmd: 0,
        eofAcceptRule: s.eofAcceptRule,
        eofTagCmd: 0,
        saveMarker: s.saveMarker,
        transitions: <TdfaTransition>[
          for (final t in _normalizedSortedTransitions(s.transitions))
            TdfaTransition(
              classId: t.classId,
              to: t.to,
              tagCmd: 0,
              lookaheadAcceptRule: t.lookaheadAcceptRule,
              lookaheadTagCmd: 0,
            ),
        ],
      ),
  ],
);
