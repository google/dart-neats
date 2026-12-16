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
import 'charset.dart';
import 'determinize.dart';
import 'ir.dart';

/// Result of Pass 6 fallback, diagnostic, and capture-nullability analysis.
final class FallbackAnalysisResult {
  /// Creates an immutable view of Pass 6 analysis results.
  FallbackAnalysisResult({
    required this.tdfa,
    required List<bool> fallthru,
    required this.needsMarker,
    required List<Set<int>> nonNullCaptureGroups,
  }) : fallthru = List<bool>.unmodifiable(fallthru),
       nonNullCaptureGroups = List<Set<int>>.unmodifiable(<Set<int>>[
         for (final s in nonNullCaptureGroups) Set<int>.unmodifiable(s),
       ]);

  /// The mutated [Tdfa] with updated `saveMarker`, `needsMarker`, `fallthru`,
  /// and `fallbackAnalyzed = true`.
  final Tdfa tdfa;

  /// Unmodifiable per-state fallthru bitmap (`length == tdfa.states.length`).
  final List<bool> fallthru;

  /// Whether runtime fallback marker tracking is required.
  final bool needsMarker;

  /// Per-rule unmodifiable set of 1-based capture group indices guaranteed
  /// non-null (`startReg >= 0 && endReg >= 0`) on every reachable observable
  /// accepting path of that rule.
  final List<Set<int>> nonNullCaptureGroups;
}

/// Computes the exact per-state `fallthru` bitmap for [tdfa] without mutating
/// [tdfa].
///
/// Accounts for all three acceptance sites (`acceptRule`, `eofAcceptRule`,
/// `lookaheadAcceptRule`), omitted pure dead arcs, and Decision #5 effective
/// match-end tracking under `MatchPolicy.longestMatch` whenever any rule has
/// `matchEndReg != null` (including single-rule scanners).
List<bool> computeFallthru(Tdfa tdfa) {
  final reachable = _computeReachable(tdfa);
  final (fallthru, _, _) = _computeFallthruAndMarkers(tdfa, reachable);
  return fallthru;
}

/// Runs Pass 6: unified 3-site + Decision #5 `fallthru` fixpoint, exact
/// `saveMarker` and `needsMarker`, shadowed-rule rejection, empty-match
/// rejection (including empty `r1` in `r1(?=r2)`), and MOP-exact forward
/// must-analysis for optional-capture nullability.
///
/// Validation runs before any state mutation so [tdfa] remains untouched if
/// [ScannerCompileException] is thrown.
FallbackAnalysisResult analyzeFallbacksAndDiagnostics(
  Tdfa tdfa, {
  bool allowEmptyMatch = false,
  bool checkShadowing = true,
}) {
  final reachable = _computeReachable(tdfa);
  final (fallthru, saveMarker, needsMarker) = _computeFallthruAndMarkers(
    tdfa,
    reachable,
  );

  final useEffectiveEnd = _usesEffectiveEnd(tdfa);
  if (checkShadowing || !allowEmptyMatch) {
    final exactDiag = useEffectiveEnd
        ? _analyzeEffectiveEndDiagnostics(
            tdfa,
            saveMarker,
            maxConfigs: _kMaxEffectiveEndDiagConfigs,
          )
        : null;
    if (exactDiag != null) {
      final (observable, emptyMatching) = exactDiag;
      if (checkShadowing) {
        _throwIfShadowed(tdfa.rules, observable);
      }
      if (!allowEmptyMatch) {
        _throwIfEmptyMatch(tdfa.rules, emptyMatching);
      }
    } else {
      if (checkShadowing) {
        _checkShadowedRules(tdfa, reachable, fallthru);
      }
      if (!allowEmptyMatch) {
        _checkEmptyMatches(
          tdfa,
          fallthru,
          saveMarker,
          useEffectiveEnd: useEffectiveEnd,
        );
      }
    }
  }

  final nonNullCaptureGroups = _computeNonNullCaptures(
    tdfa,
    fallthru,
    saveMarker,
  );

  // Atomic commit after all static diagnostics have passed.
  final states = tdfa.states;
  for (var i = 0; i < states.length; i++) {
    states[i].saveMarker = saveMarker[i];
  }
  tdfa.needsMarker = needsMarker;
  tdfa.fallthru = fallthru;
  tdfa.fallbackAnalyzed = true;

  return FallbackAnalysisResult(
    tdfa: tdfa,
    fallthru: fallthru,
    needsMarker: needsMarker,
    nonNullCaptureGroups: nonNullCaptureGroups,
  );
}

/// Standalone exact forward must-analysis computing per-rule unmodifiable sets
/// of 1-based capture group indices guaranteed non-null on every reachable
/// observable accepting path of [tdfa].
///
/// Does not mutate [tdfa].
List<Set<int>> computeNonNullCaptures(Tdfa tdfa) {
  final n = tdfa.states.length;
  final List<bool> fallthru;
  final List<bool> saveMarker;
  if (tdfa.fallbackAnalyzed &&
      tdfa.fallthru != null &&
      tdfa.fallthru!.length == n) {
    fallthru = tdfa.fallthru!;
    saveMarker = <bool>[for (final s in tdfa.states) s.saveMarker];
  } else {
    final reachable = _computeReachable(tdfa);
    final (computedFallthru, computedSaveMarker, _) =
        _computeFallthruAndMarkers(tdfa, reachable);
    fallthru = computedFallthru;
    saveMarker = computedSaveMarker;
  }
  return _computeNonNullCaptures(tdfa, fallthru, saveMarker);
}

// ---------------------------------------------------------------------------
// Internal Helpers
// ---------------------------------------------------------------------------

bool _usesEffectiveEnd(Tdfa tdfa) =>
    tdfa.matchPolicy == MatchPolicy.longestMatch &&
    tdfa.rules.any((r) => r.matchEndReg != null);

List<bool> _computeReachable(Tdfa tdfa) {
  final states = tdfa.states;
  final n = states.length;
  final reachable = List<bool>.filled(n, false);
  final queue = <int>[];

  for (final startId in tdfa.startStates.values) {
    if (startId >= 0 && startId < n && !reachable[startId]) {
      reachable[startId] = true;
      queue.add(startId);
    }
  }

  var cursor = 0;
  while (cursor < queue.length) {
    final q = queue[cursor++];
    for (final t in states[q].transitions) {
      final to = t.to;
      if (to != null && !reachable[to]) {
        reachable[to] = true;
        queue.add(to);
      }
    }
  }

  return reachable;
}

(List<bool>, List<bool>, bool) _computeFallthruAndMarkers(
  Tdfa tdfa,
  List<bool> reachable,
) {
  final states = tdfa.states;
  final rules = tdfa.rules;
  final n = states.length;
  final nonEofClassCount = tdfa.alphabet.classCount - 1;
  final useEffectiveEnd = _usesEffectiveEnd(tdfa);

  bool guaranteedBeat(int? ruleId) =>
      ruleId != null && (!useEffectiveEnd || rules[ruleId].matchEndReg == null);

  final fallthru = List<bool>.filled(n, false);
  final rev = List<List<int>>.generate(n, (_) => <int>[]);
  final queue = <int>[];

  for (var q = 0; q < n; q++) {
    if (!reachable[q]) continue;
    final s = states[q];

    if (s.acceptRule != null) {
      // Under Decision #5 (longestMatch + any matchEndReg != null), a state
      // accepting a trailing-lookahead rule does not unconditionally beat a
      // predecessor's saved marker, so it must remain fallthru = true.
      if (!guaranteedBeat(s.acceptRule)) {
        fallthru[q] = true;
        queue.add(q);
      }
      continue;
    }

    // s.acceptRule == null: check EOF exit, omitted pure dead arcs, and dead
    // transitions whose lookahead acceptance cannot unconditionally beat a
    // predecessor's saved marker.
    var isSeed =
        !guaranteedBeat(s.eofAcceptRule) ||
        s.transitions.length < nonEofClassCount;

    if (!isSeed) {
      for (final t in s.transitions) {
        if (t.to == null && !guaranteedBeat(t.lookaheadAcceptRule)) {
          isSeed = true;
          break;
        }
      }
    }

    if (isSeed) {
      fallthru[q] = true;
      queue.add(q);
    } else {
      for (final t in s.transitions) {
        final to = t.to;
        if (to != null && !guaranteedBeat(t.lookaheadAcceptRule)) {
          rev[to].add(q);
        }
      }
    }
  }

  // O(V + E) reverse-edge BFS propagating fallthru backward.
  var cursor = 0;
  while (cursor < queue.length) {
    final v = queue[cursor++];
    for (final u in rev[v]) {
      if (!fallthru[u]) {
        fallthru[u] = true;
        queue.add(u);
      }
    }
  }

  final saveMarker = List<bool>.filled(n, false);
  var needsMarker = false;

  for (var sId = 0; sId < n; sId++) {
    if (!reachable[sId]) continue;
    final s = states[sId];
    if (s.acceptRule != null) {
      for (final t in s.transitions) {
        final to = t.to;
        if (to != null && fallthru[to]) {
          saveMarker[sId] = true;
          needsMarker = true;
          break;
        }
      }
    } else if (!needsMarker) {
      for (final t in s.transitions) {
        final to = t.to;
        if (t.lookaheadAcceptRule != null && to != null && fallthru[to]) {
          needsMarker = true;
          break;
        }
      }
    }
  }

  return (fallthru, saveMarker, needsMarker);
}

const int _kMaxEffectiveEndDiagConfigs = 250000;

void _throwIfShadowed(List<TdfaRule> rules, List<bool> observable) {
  for (var r = 0; r < rules.length; r++) {
    if (!observable[r]) {
      throw ScannerCompileException(
        'Rule is shadowed by earlier or longer-matching rules and can never '
        'match',
        ruleName: rules[r].name,
      );
    }
  }
}

void _throwIfEmptyMatch(List<TdfaRule> rules, List<bool> emptyMatching) {
  for (var r = 0; r < rules.length; r++) {
    if (emptyMatching[r]) {
      throw ScannerCompileException(
        'Rule can match the empty string, which is forbidden when '
        'allowEmptyMatch is false',
        ruleName: rules[r].name,
      );
    }
  }
}

/// Exact compressed-rank forward reachability BFS for Decision #5
/// (`MatchPolicy.longestMatch` with at least one `matchEndReg != null` rule).
///
/// Mirrors `interpretScannerIr` (`ir.dart:1089-1198`) verbatim across all 5
/// execution sites over `(state, matchedRule, bestEndRank, trackedRegs,
/// curRank)` where rank `0` is pinned exclusively to `pos == start`, `-1`
/// denotes unset, and strictly positive ranks (`pos > start`) are compressed
/// order-preservingly into `1, 2, ...`.
///
/// Returns `(observable, emptyMatching)` indexed by rule ID, or `null` if the
/// [maxConfigs] state cap is exceeded (allowing fallback to conservative
/// diagnostics).
(List<bool>, List<bool>)? _analyzeEffectiveEndDiagnostics(
  Tdfa tdfa,
  List<bool> saveMarker, {
  required int maxConfigs,
}) {
  final rules = tdfa.rules;
  final ruleCount = rules.length;
  if (ruleCount == 0) {
    return (const <bool>[], const <bool>[]);
  }

  final states = tdfa.states;
  final n = states.length;
  final regCount = tdfa.registerCount;
  final tagCommands = tdfa.tagCommands;
  final nonEofClassCount = tdfa.alphabet.classCount - 1;

  // Compute trackedRegs: backward transitive closure of {r.matchEndReg} under
  // IrTagOp.copy across tagCommands (excludes non-matchEnd capture registers).
  final tracked = List<bool>.filled(regCount, false);
  final regQueue = <int>[];
  for (var r = 0; r < ruleCount; r++) {
    final me = rules[r].matchEndReg;
    if (me != null && !tracked[me]) {
      tracked[me] = true;
      regQueue.add(me);
    }
  }

  if (regCount > 0 && regQueue.isNotEmpty) {
    final copySrcs = List<List<int>>.generate(regCount, (_) => <int>[]);
    for (var ci = 0; ci < tagCommands.length; ci++) {
      final ops = tagCommands[ci];
      for (var oi = 0; oi < ops.length; oi++) {
        final op = ops[oi];
        if (op.op == IrTagOpKind.copy) {
          copySrcs[op.dst].add(op.src!);
        }
      }
    }
    var rCursor = 0;
    while (rCursor < regQueue.length) {
      final dst = regQueue[rCursor++];
      for (final src in copySrcs[dst]) {
        if (!tracked[src]) {
          tracked[src] = true;
          regQueue.add(src);
        }
      }
    }
  }

  final regToSlot = Int32List(regCount)..fillRange(0, regCount, -1);
  var trackedCount = 0;
  for (var reg = 0; reg < regCount; reg++) {
    if (tracked[reg]) {
      regToSlot[reg] = trackedCount++;
    }
  }

  final ruleMatchEndSlot = Int32List(ruleCount);
  for (var r = 0; r < ruleCount; r++) {
    final me = rules[r].matchEndReg;
    ruleMatchEndSlot[r] = me != null ? regToSlot[me] : -1;
  }

  // Project tagCommands onto tracked slots 0..trackedCount - 1.
  final trackedCmds = List<List<IrTagOp>>.generate(tagCommands.length, (ci) {
    final ops = tagCommands[ci];
    if (ops.isEmpty) return const <IrTagOp>[];
    List<IrTagOp>? filtered;
    for (var i = 0; i < ops.length; i++) {
      final op = ops[i];
      final dSlot = regToSlot[op.dst];
      if (dSlot < 0) continue;
      filtered ??= <IrTagOp>[];
      switch (op.op) {
        case IrTagOpKind.setPos:
          filtered.add(IrTagOp.setPos(dSlot));
        case IrTagOpKind.setNeg:
          filtered.add(IrTagOp.setNeg(dSlot));
        case IrTagOpKind.copy:
          filtered.add(IrTagOp.copy(dst: dSlot, src: regToSlot[op.src!]));
      }
    }
    return filtered ?? const <IrTagOp>[];
  });

  // Flat rank-vector layout:
  //   [0]                        : bestEndRank (-1 if matchedRule < 0, 0 == start, >= 1 > start)
  //   [1 .. trackedCount]        : trackedRegs[0 .. trackedCount - 1]
  //   [offCurRank]               : curRank (0 at depth 0, >= 1 at depth >= 1)
  const offBestEnd = 0;
  const offRegs = 1;
  final offCurRank = 1 + trackedCount;
  final vecLen = offCurRank + 1;

  void execTrackedOps(Int32List v, List<IrTagOp> ops, int atRank) {
    for (var i = 0; i < ops.length; i++) {
      final op = ops[i];
      switch (op.op) {
        case IrTagOpKind.setPos:
          v[offRegs + op.dst] = atRank;
        case IrTagOpKind.setNeg:
          v[offRegs + op.dst] = -1;
        case IrTagOpKind.copy:
          v[offRegs + op.dst] = v[offRegs + op.src!];
      }
    }
  }

  int recordAccept(
    Int32List v,
    int curMatchedRule,
    int ruleId,
    int tagCmdId,
    int atRank,
  ) {
    if (tagCmdId != 0) {
      final ops = trackedCmds[tagCmdId];
      if (ops.isNotEmpty) {
        execTrackedOps(v, ops, atRank);
      }
    }
    final meSlot = ruleMatchEndSlot[ruleId];
    final candEnd = (meSlot >= 0 && v[offRegs + meSlot] >= 0)
        ? v[offRegs + meSlot]
        : atRank;
    final prevEnd = v[offBestEnd];
    if (curMatchedRule < 0 ||
        candEnd > prevEnd ||
        (candEnd == prevEnd && ruleId <= curMatchedRule)) {
      v[offBestEnd] = candEnd;
      return ruleId;
    }
    return curMatchedRule;
  }

  final distinctScratch = Int32List(vecLen);
  void compressRanks(Int32List v) {
    var count = 0;
    for (var i = 0; i < vecLen; i++) {
      final val = v[i];
      if (val <= 0) continue; // Pin -1 (unset) and 0 (start) unchanged.
      var pos = count;
      var dup = false;
      for (var j = 0; j < count; j++) {
        final cur = distinctScratch[j];
        if (cur == val) {
          dup = true;
          break;
        }
        if (cur > val) {
          pos = j;
          break;
        }
      }
      if (dup) continue;
      for (var j = count; j > pos; j--) {
        distinctScratch[j] = distinctScratch[j - 1];
      }
      distinctScratch[pos] = val;
      count++;
    }
    for (var i = 0; i < vecLen; i++) {
      final val = v[i];
      if (val <= 0) continue;
      var lo = 0;
      var hi = count - 1;
      while (lo <= hi) {
        final mid = (lo + hi) >>> 1;
        final mv = distinctScratch[mid];
        if (val < mv) {
          hi = mid - 1;
        } else if (val > mv) {
          lo = mid + 1;
        } else {
          v[i] = mid + 1; // Strictly positive ranks map to 1..count.
          break;
        }
      }
    }
  }

  final observable = List<bool>.filled(ruleCount, false);
  final emptyMatching = List<bool>.filled(ruleCount, false);

  void recordTerminal(int winRule, int winEndRank) {
    if (winRule >= 0) {
      observable[winRule] = true;
      if (winEndRank == 0) {
        emptyMatching[winRule] = true;
      }
    }
  }

  final visited = <_EffEndKey>{};
  final queue = <_EffEndKey>[];

  bool enqueue(int stateId, int matchedRule, Int32List v) {
    compressRanks(v);
    final key = _EffEndKey(stateId, matchedRule, Int32List.fromList(v));
    if (visited.add(key)) {
      if (visited.length > maxConfigs) {
        return false;
      }
      queue.add(key);
    }
    return true;
  }

  // Deduplicate start states in deterministic order.
  final uniqueStarts = <int>[];
  final seenStart = List<bool>.filled(n, false);
  for (final s0 in tdfa.startStates.values) {
    if (s0 >= 0 && s0 < n && !seenStart[s0]) {
      seenStart[s0] = true;
      uniqueStarts.add(s0);
    }
  }

  final scratch = Int32List(vecLen);
  for (final s0 in uniqueStarts) {
    scratch.fillRange(0, vecLen, -1);
    scratch[offCurRank] = 0;
    var matchedRule = -1;
    // Site 1: Start-state saveMarker check at pos == start (rank 0).
    if (saveMarker[s0]) {
      matchedRule = recordAccept(
        scratch,
        matchedRule,
        states[s0].acceptRule!,
        states[s0].finalTagCmd,
        0,
      );
    }
    if (!enqueue(s0, matchedRule, scratch)) {
      return null;
    }
  }

  var cursor = 0;
  while (cursor < queue.length) {
    final cur = queue[cursor++];
    final q = cur.state;
    final curMatchedRule = cur.matchedRule;
    final curVec = cur.ranks;
    final curRank = curVec[offCurRank];
    final s = states[q];

    // Site 5: EOF exit at current position (Decision #4 skips when saveMarker).
    scratch.setAll(0, curVec);
    var eofRule = curMatchedRule;
    if (!saveMarker[q] && s.eofAcceptRule != null) {
      eofRule = recordAccept(
        scratch,
        eofRule,
        s.eofAcceptRule!,
        s.eofTagCmd,
        curRank,
      );
    }
    recordTerminal(eofRule, scratch[offBestEnd]);

    // Site 3 (omitted dead exit): at least one non-EOF class has no transition.
    if (s.transitions.length < nonEofClassCount) {
      scratch.setAll(0, curVec);
      var deadRule = curMatchedRule;
      if (!saveMarker[q] && s.acceptRule != null) {
        deadRule = recordAccept(
          scratch,
          deadRule,
          s.acceptRule!,
          s.finalTagCmd,
          curRank,
        );
      }
      recordTerminal(deadRule, scratch[offBestEnd]);
    }

    final nextRank = curRank + 1;
    for (final t in s.transitions) {
      scratch.setAll(0, curVec);
      var nextRule = curMatchedRule;

      // Site 2: Pre-step lookaheadAcceptRule at curRank before tagCmd.
      final laRule = t.lookaheadAcceptRule;
      if (laRule != null) {
        nextRule = recordAccept(
          scratch,
          nextRule,
          laRule,
          t.lookaheadTagCmd,
          curRank,
        );
      }

      // Site 3: Explicit dead exit (to == null) vs consuming tagCmd.
      final to = t.to;
      if (to == null) {
        if (!saveMarker[q] && laRule == null && s.acceptRule != null) {
          nextRule = recordAccept(
            scratch,
            nextRule,
            s.acceptRule!,
            s.finalTagCmd,
            curRank,
          );
        }
        recordTerminal(nextRule, scratch[offBestEnd]);
        continue;
      }

      if (t.tagCmd != 0) {
        final ops = trackedCmds[t.tagCmd];
        if (ops.isNotEmpty) {
          execTrackedOps(scratch, ops, curRank);
        }
      }

      // Site 4: Entered target saveMarker check at nextRank.
      if (saveMarker[to]) {
        nextRule = recordAccept(
          scratch,
          nextRule,
          states[to].acceptRule!,
          states[to].finalTagCmd,
          nextRank,
        );
      }

      scratch[offCurRank] = nextRank;
      if (!enqueue(to, nextRule, scratch)) {
        return null;
      }
    }
  }

  return (observable, emptyMatching);
}

@immutable
final class _EffEndKey {
  _EffEndKey(this.state, this.matchedRule, this.ranks)
    : _hash = Object.hash(state, matchedRule, Object.hashAll(ranks));

  final int state;
  final int matchedRule;
  final Int32List ranks;
  final int _hash;

  @override
  bool operator ==(Object other) {
    if (identical(this, other)) return true;
    if (other is! _EffEndKey ||
        state != other.state ||
        matchedRule != other.matchedRule ||
        ranks.length != other.ranks.length) {
      return false;
    }
    for (var i = 0; i < ranks.length; i++) {
      if (ranks[i] != other.ranks[i]) return false;
    }
    return true;
  }

  @override
  int get hashCode => _hash;
}

void _checkShadowedRules(
  Tdfa tdfa,
  List<bool> reachable,
  List<bool> fallthru,
) {
  final rules = tdfa.rules;
  if (rules.isEmpty) return;

  final states = tdfa.states;
  final observable = List<bool>.filled(rules.length, false);

  for (var q = 0; q < states.length; q++) {
    if (!reachable[q]) continue;
    final s = states[q];
    if (s.acceptRule != null) {
      observable[s.acceptRule!] = true;
    }
    if (s.eofAcceptRule != null) {
      observable[s.eofAcceptRule!] = true;
    }
    for (final t in s.transitions) {
      final laRule = t.lookaheadAcceptRule;
      if (laRule != null && (t.to == null || fallthru[t.to!])) {
        observable[laRule] = true;
      }
    }
  }

  _throwIfShadowed(rules, observable);
}

void _checkEmptyMatches(
  Tdfa tdfa,
  List<bool> fallthru,
  List<bool> saveMarker, {
  required bool useEffectiveEnd,
}) {
  final rules = tdfa.rules;
  if (rules.isEmpty) return;

  final states = tdfa.states;
  final n = states.length;

  // Deduplicate start states in deterministic canonical order.
  final uniqueStarts = <int>[];
  final seenStart = List<bool>.filled(n, false);
  for (final s0 in tdfa.startStates.values) {
    if (!seenStart[s0]) {
      seenStart[s0] = true;
      uniqueStarts.add(s0);
    }
  }

  var minEmptyRule = -1;
  void recordEmpty(int ruleId) {
    if (minEmptyRule < 0 || ruleId < minEmptyRule) {
      minEmptyRule = ruleId;
    }
  }

  // Case A: Direct depth-0 acceptance at pos == start.
  for (final s0 in uniqueStarts) {
    final s = states[s0];
    if (s.acceptRule != null) {
      recordEmpty(s.acceptRule!);
    }
    if (s.eofAcceptRule != null) {
      recordEmpty(s.eofAcceptRule!);
    }
    for (final t in s.transitions) {
      final laRule = t.lookaheadAcceptRule;
      if (laRule != null && (t.to == null || fallthru[t.to!])) {
        recordEmpty(laRule);
      }
    }
  }

  // Case B: Consuming trailing lookahead r1(?=r2) where r1 can match empty
  // (pos > start, but regs[matchEndReg] == start).
  final regCount = tdfa.registerCount;
  if (regCount > 0 && rules.any((r) => r.matchEndReg != null)) {
    final tagCommands = tdfa.tagCommands;
    final canBeStart = List<Uint8List?>.filled(n, null);
    final inQueue = List<bool>.filled(n, false);
    final queue = <int>[];

    final zeroVec = Uint8List(regCount);
    final entryBuf = Uint8List(regCount);
    final laBuf = Uint8List(regCount);
    final nextBuf = Uint8List(regCount);

    void enqueueState(int target, Uint8List incoming) {
      final existing = canBeStart[target];
      if (existing == null) {
        canBeStart[target] = Uint8List.fromList(incoming);
        inQueue[target] = true;
        queue.add(target);
      } else if (_mergeOr(existing, incoming) && !inQueue[target]) {
        inQueue[target] = true;
        queue.add(target);
      }
    }

    // Step B1: Depth-0 transitions out of each start state execute at
    // pos == start BEFORE pos++ (ir.dart:1122-1156).
    for (final s0 in uniqueStarts) {
      final s = states[s0];
      final Uint8List startEntryVec;
      if (saveMarker[s0] && s.finalTagCmd != 0) {
        _applyMayStart(
          zeroVec,
          tagCommands[s.finalTagCmd],
          entryBuf,
          atStartPos: true,
        );
        startEntryVec = entryBuf;
      } else {
        startEntryVec = zeroVec;
      }

      for (final t in s.transitions) {
        final to = t.to;
        if (to == null) continue;
        final Uint8List preTransVec;
        if (t.lookaheadAcceptRule != null && t.lookaheadTagCmd != 0) {
          _applyMayStart(
            startEntryVec,
            tagCommands[t.lookaheadTagCmd],
            laBuf,
            atStartPos: true,
          );
          preTransVec = laBuf;
        } else {
          preTransVec = startEntryVec;
        }
        _applyMayStart(
          preTransVec,
          tagCommands[t.tagCmd],
          nextBuf,
          atStartPos: true,
        );
        enqueueState(to, nextBuf);
      }
    }

    // Step B2: Monotone depth >= 1 forward MAY worklist fixpoint (pos > start).
    var cursor = 0;
    while (cursor < queue.length) {
      final q = queue[cursor++];
      inQueue[q] = false;
      final s = states[q];
      final vec = canBeStart[q]!;

      final Uint8List entryVec;
      if (saveMarker[q] && s.finalTagCmd != 0) {
        _applyMayStart(
          vec,
          tagCommands[s.finalTagCmd],
          entryBuf,
          atStartPos: false,
        );
        entryVec = entryBuf;
      } else {
        entryVec = vec;
      }

      // Under useEffectiveEnd, a depth >= 1 saveMarker whose rule is guaranteed
      // to record marker > start prevents any downstream empty match from ever
      // winning. Monotone: if entryVec[me] later becomes 1, q is re-enqueued.
      if (useEffectiveEnd && saveMarker[q]) {
        final me = rules[s.acceptRule!].matchEndReg;
        if (me == null || entryVec[me] == 0) {
          continue;
        }
      }

      for (final t in s.transitions) {
        final to = t.to;
        if (to == null) continue;

        final Uint8List laVec;
        if (t.lookaheadAcceptRule != null && t.lookaheadTagCmd != 0) {
          _applyMayStart(
            entryVec,
            tagCommands[t.lookaheadTagCmd],
            laBuf,
            atStartPos: false,
          );
          laVec = laBuf;
        } else {
          laVec = entryVec;
        }

        if (useEffectiveEnd && t.lookaheadAcceptRule != null) {
          final lme = rules[t.lookaheadAcceptRule!].matchEndReg;
          if (lme == null || laVec[lme] == 0) {
            continue;
          }
        }

        _applyMayStart(
          laVec,
          tagCommands[t.tagCmd],
          nextBuf,
          atStartPos: false,
        );
        enqueueState(to, nextBuf);
      }
    }

    // Step B3: Inspect all 3 observable acceptance sites at depth >= 1.
    for (var q = 0; q < n; q++) {
      final vec = canBeStart[q];
      if (vec == null) continue;
      final s = states[q];

      if (s.acceptRule != null) {
        final r = s.acceptRule!;
        final me = rules[r].matchEndReg;
        if (me != null) {
          _applyMayStart(
            vec,
            tagCommands[s.finalTagCmd],
            entryBuf,
            atStartPos: false,
          );
          if (entryBuf[me] != 0) {
            recordEmpty(r);
          }
        }
      } else if (s.eofAcceptRule != null) {
        final r = s.eofAcceptRule!;
        final me = rules[r].matchEndReg;
        if (me != null) {
          _applyMayStart(
            vec,
            tagCommands[s.eofTagCmd],
            entryBuf,
            atStartPos: false,
          );
          if (entryBuf[me] != 0) {
            recordEmpty(r);
          }
        }
      }

      final Uint8List transBaseVec;
      if (saveMarker[q] && s.finalTagCmd != 0) {
        _applyMayStart(
          vec,
          tagCommands[s.finalTagCmd],
          entryBuf,
          atStartPos: false,
        );
        transBaseVec = entryBuf;
      } else {
        transBaseVec = vec;
      }

      var dominatedBySaveMarker = false;
      if (useEffectiveEnd && saveMarker[q]) {
        final me = rules[s.acceptRule!].matchEndReg;
        if (me == null || transBaseVec[me] == 0) {
          dominatedBySaveMarker = true;
        }
      }

      if (!dominatedBySaveMarker) {
        for (final t in s.transitions) {
          final laRule = t.lookaheadAcceptRule;
          if (laRule == null || (t.to != null && !fallthru[t.to!])) continue;
          final me = rules[laRule].matchEndReg;
          if (me != null) {
            _applyMayStart(
              transBaseVec,
              tagCommands[t.lookaheadTagCmd],
              laBuf,
              atStartPos: false,
            );
            if (laBuf[me] != 0) {
              recordEmpty(laRule);
            }
          }
        }
      }
    }
  }

  if (minEmptyRule >= 0) {
    throw ScannerCompileException(
      'Rule can match the empty string, which is forbidden when '
      'allowEmptyMatch is false',
      ruleName: rules[minEmptyRule].name,
    );
  }
}

List<Set<int>> _computeNonNullCaptures(
  Tdfa tdfa,
  List<bool> fallthru,
  List<bool> saveMarker,
) {
  final rules = tdfa.rules;
  final regCount = tdfa.registerCount;
  if (rules.isEmpty ||
      regCount == 0 ||
      !rules.any((r) => r.captures.isNotEmpty)) {
    return List<Set<int>>.unmodifiable(
      List<Set<int>>.filled(rules.length, const <int>{}),
    );
  }

  final states = tdfa.states;
  final n = states.length;
  final tagCommands = tdfa.tagCommands;

  // Forward MUST-analysis (distributive over bitwise AND => MFP == MOP):
  //   null  = unvisited (top)
  //   1     = guaranteed >= 0 on ALL paths into state entry
  //   0     = may be -1 (unmatched / uninitialized)
  final mustNonNull = List<Uint8List?>.filled(n, null);
  final inQueue = List<bool>.filled(n, false);
  final queue = <int>[];

  for (final s0 in tdfa.startStates.values) {
    if (mustNonNull[s0] == null) {
      mustNonNull[s0] = Uint8List(regCount); // All 0s (regs initialized to -1).
      inQueue[s0] = true;
      queue.add(s0);
    }
  }

  final entryBuf = Uint8List(regCount);
  final laBuf = Uint8List(regCount);
  final nextBuf = Uint8List(regCount);
  final tmpBuf = Uint8List(regCount);

  var cursor = 0;
  while (cursor < queue.length) {
    final q = queue[cursor++];
    inQueue[q] = false;
    final s = states[q];
    final vec = mustNonNull[q]!;

    final Uint8List entryVec;
    if (saveMarker[q] && s.finalTagCmd != 0) {
      _applyMust(vec, tagCommands[s.finalTagCmd], entryBuf);
      entryVec = entryBuf;
    } else {
      entryVec = vec;
    }

    for (final t in s.transitions) {
      final to = t.to;
      if (to == null) continue;

      final Uint8List laVec;
      if (t.lookaheadAcceptRule != null && t.lookaheadTagCmd != 0) {
        _applyMust(entryVec, tagCommands[t.lookaheadTagCmd], laBuf);
        laVec = laBuf;
      } else {
        laVec = entryVec;
      }

      _applyMust(laVec, tagCommands[t.tagCmd], nextBuf);

      final existing = mustNonNull[to];
      if (existing == null) {
        mustNonNull[to] = Uint8List.fromList(nextBuf);
        inQueue[to] = true;
        queue.add(to);
      } else if (_mergeAnd(existing, nextBuf) && !inQueue[to]) {
        inQueue[to] = true;
        queue.add(to);
      }
    }
  }

  final ruleObserved = List<bool>.filled(rules.length, false);
  final ruleCapNonNull = <List<bool>>[
    for (final r in rules) List<bool>.filled(r.captures.length, true),
  ];

  void visitAccept(int ruleId, int cmdId, Uint8List stateVec) {
    ruleObserved[ruleId] = true;
    final caps = rules[ruleId].captures;
    if (caps.isEmpty) return;

    _applyMust(stateVec, tagCommands[cmdId], tmpBuf);
    final flags = ruleCapNonNull[ruleId];
    for (var ci = 0; ci < caps.length; ci++) {
      if (!flags[ci]) continue;
      final cap = caps[ci];
      if (tmpBuf[cap.startReg] == 0 || tmpBuf[cap.endReg] == 0) {
        flags[ci] = false;
      }
    }
  }

  for (var q = 0; q < n; q++) {
    final vec = mustNonNull[q];
    if (vec == null) continue;
    final s = states[q];

    if (s.acceptRule != null) {
      visitAccept(s.acceptRule!, s.finalTagCmd, vec);
    } else if (s.eofAcceptRule != null) {
      visitAccept(s.eofAcceptRule!, s.eofTagCmd, vec);
    }

    final Uint8List transBaseVec;
    if (saveMarker[q] && s.finalTagCmd != 0) {
      _applyMust(vec, tagCommands[s.finalTagCmd], entryBuf);
      transBaseVec = entryBuf;
    } else {
      transBaseVec = vec;
    }

    for (final t in s.transitions) {
      final laRule = t.lookaheadAcceptRule;
      if (laRule != null && (t.to == null || fallthru[t.to!])) {
        visitAccept(laRule, t.lookaheadTagCmd, transBaseVec);
      }
    }
  }

  return List<Set<int>>.unmodifiable(<Set<int>>[
    for (var r = 0; r < rules.length; r++)
      if (!ruleObserved[r] || rules[r].captures.isEmpty)
        const <int>{}
      else
        Set<int>.unmodifiable(<int>{
          for (var ci = 0; ci < rules[r].captures.length; ci++)
            if (ruleCapNonNull[r][ci]) rules[r].captures[ci].group,
        }),
  ]);
}

void _applyMayStart(
  Uint8List src,
  List<IrTagOp> ops,
  Uint8List out, {
  required bool atStartPos,
}) {
  out.setAll(0, src);
  final posVal = atStartPos ? 1 : 0;
  for (var i = 0; i < ops.length; i++) {
    final op = ops[i];
    switch (op.op) {
      case IrTagOpKind.setPos:
        out[op.dst] = posVal;
      case IrTagOpKind.setNeg:
        out[op.dst] = 0;
      case IrTagOpKind.copy:
        out[op.dst] = out[op.src!];
    }
  }
}

void _applyMust(Uint8List src, List<IrTagOp> ops, Uint8List out) {
  out.setAll(0, src);
  for (var i = 0; i < ops.length; i++) {
    final op = ops[i];
    switch (op.op) {
      case IrTagOpKind.setPos:
        out[op.dst] = 1;
      case IrTagOpKind.setNeg:
        out[op.dst] = 0;
      case IrTagOpKind.copy:
        out[op.dst] = out[op.src!];
    }
  }
}

bool _mergeOr(Uint8List target, Uint8List incoming) {
  var changed = false;
  for (var i = 0; i < target.length; i++) {
    final v = target[i] | incoming[i];
    if (v != target[i]) {
      target[i] = v;
      changed = true;
    }
  }
  return changed;
}

bool _mergeAnd(Uint8List target, Uint8List incoming) {
  var changed = false;
  for (var i = 0; i < target.length; i++) {
    final v = target[i] & incoming[i];
    if (v != target[i]) {
      target[i] = v;
      changed = true;
    }
  }
  return changed;
}
