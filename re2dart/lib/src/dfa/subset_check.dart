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
import '../syntax/ast.dart';
import 'charset.dart';
import 'determinize.dart';
import 'fallback.dart';
import 'ir.dart';
import 'minimize.dart';
import 'regalloc.dart';
import 'tnfa.dart';

/// Supported compile-time-verified numeric capture target types.
enum CaptureTargetType {
  /// Dart `int` syntax `[+-]?(?:[0-9]+|0[xX][0-9a-fA-F]+)` (zero whitespace).
  intType,

  /// Dart `double` syntax
  /// `[+-]?(?:(?:[0-9]+(?:\.[0-9]*)?|\.[0-9]+)(?:[eE][+-]?[0-9]+)?|Infinity|NaN)`
  /// (zero whitespace).
  doubleType,

  /// Dart `BigInt` syntax `[+-]?(?:[0-9]+|0[xX][0-9a-fA-F]+)` (zero whitespace).
  bigIntType,
}

/// Result of verifying whether a capture group's language is a subset of a
/// target numeric syntax.
@immutable
final class SubsetCheckResult {
  /// Creates a subset-verification result.
  const SubsetCheckResult({
    required this.isValid,
    this.counterexample,
    this.isGuaranteed64BitInt = false,
  }) : assert(
         isValid ? counterexample == null : counterexample != null,
         'Invalid SubsetCheckResult must include a counterexample and valid '
         'SubsetCheckResult must not',
       ),
       assert(
         !isGuaranteed64BitInt || isValid,
         'isGuaranteed64BitInt cannot be true when isValid is false',
       );

  /// `true` iff every string matched by the (soundly over-approximated)
  /// capture language belongs to the target syntax.
  final bool isValid;

  /// Shortest counterexample string in UTF-16 code units when `!isValid`;
  /// `null` when `isValid`.
  final String? counterexample;

  /// `true` iff `targetType == CaptureTargetType.intType && isValid` AND every
  /// string matched by the capture is mathematically guaranteed to evaluate to
  /// a signed 64-bit integer in `[-9223372036854775808, 9223372036854775807]`.
  /// Always `false` for `doubleType`, `bigIntType`, or `!isValid`.
  final bool isGuaranteed64BitInt;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is SubsetCheckResult &&
          isValid == other.isValid &&
          counterexample == other.counterexample &&
          isGuaranteed64BitInt == other.isGuaranteed64BitInt;

  @override
  int get hashCode => Object.hash(
    SubsetCheckResult,
    isValid,
    counterexample,
    isGuaranteed64BitInt,
  );

  @override
  String toString() =>
      'SubsetCheckResult(isValid: $isValid, counterexample: $counterexample, '
      'isGuaranteed64BitInt: $isGuaranteed64BitInt)';
}

/// Checks whether the language of [captureBody] (soundly over-approximated by
/// stripping assertions and zero-width lookaheads) is a subset of the exact
/// zero-whitespace syntax for [targetType].
///
/// Uses a polynomial layered 0-1 product BFS over `N_G x D_T`, returning a
/// shortest human-readable counterexample witness on failure. When
/// `targetType == CaptureTargetType.intType` and the check succeeds, runs
/// co-reachability trimming + iterative Tarjan SCC + forward topological
/// `BigInt` DP to prove exact signed 64-bit integer bounds `[-2^63, 2^63 - 1]`.
///
/// Throws [RangeError] if [maxDfaStates] `< 1`.
/// Throws [ScannerCompileException] if automaton construction or product
/// exploration exceeds [maxDfaStates].
SubsetCheckResult checkCaptureSubset(
  RegexNode captureBody,
  CaptureTargetType targetType, {
  bool unicode = true,
  bool caseSensitive = true,
  bool dotAll = false,
  int maxDfaStates = 50000,
}) {
  if (maxDfaStates < 1) {
    throw RangeError.value(maxDfaStates, 'maxDfaStates', 'must be >= 1');
  }

  final lowered = lowerRegexToUtf16(
    captureBody,
    unicode: unicode,
    caseSensitive: caseSensitive,
    dotAll: dotAll,
  );
  final stripped = _stripToPlainLanguage(lowered);

  // Empty language is vacuously a subset of every target language and trivially
  // fits within signed 64-bit bounds for intType.
  if (stripped is LoweredNever) {
    return SubsetCheckResult(
      isValid: true,
      isGuaranteed64BitInt: targetType == CaptureTargetType.intType,
    );
  }

  final isDouble = targetType == CaptureTargetType.doubleType;
  final boundaryNodes = isDouble ? _doubleBoundaryNodes : _intBoundaryNodes;
  final alphabet = partitionAlphabet(
    <LoweredNode>[stripped, ...boundaryNodes],
    unicode: unicode,
  );

  final k = alphabet.classCount;
  final repUnits = Int32List(k);
  final ecOrderRank = Int32List(k);
  _computeReadableClassOrder(alphabet, repUnits, ecOrderRank);

  final nfa = _buildPlainNfa(
    stripped,
    alphabet,
    maxNfaStates: _nfaBudgetFor(maxDfaStates),
    ecOrderRank: ecOrderRank,
  );

  final targetSpec = isDouble ? _doubleTargetSpec : _intTargetSpec;
  final tCount = targetSpec.stateCount;
  final deltaT = Int32List(tCount * k);
  for (var t = 0; t < tCount; t++) {
    final rowOff = t * k;
    for (var ec = 1; ec < k; ec++) {
      deltaT[rowOff + ec] = targetSpec.step(
        t,
        alphabet.representativeCodeUnit(ec),
      );
    }
  }

  final collectGraph = targetType == CaptureTargetType.intType;
  final nfaLen = nfa.stateCount;
  final denseTotal = nfaLen * tCount;
  final useDense = denseTotal <= 262144;
  final densePid = useDense
      ? (Int32List(denseTotal)..fillRange(0, denseTotal, -1))
      : null;
  final sparsePid = useDense ? null : <int, int>{};

  final pidQ = <int>[];
  final pidT = <int>[];
  final parentPid = <int>[];
  final parentEc = <int>[];
  final outEdges = collectGraph ? <List<_RawEdge>>[] : null;
  final acceptPids = <int>[];

  int getOrAllocPid(int q, int t) {
    final key = q * tCount + t;
    final existing = useDense ? densePid![key] : sparsePid![key];
    if (existing != null && existing >= 0) {
      return existing;
    }
    final pid = pidQ.length;
    if (pid >= maxDfaStates) {
      throw ScannerCompileException(
        'Subset check product state count exceeded maxDfaStates ($maxDfaStates)',
      );
    }
    if (useDense) {
      densePid![key] = pid;
    } else {
      sparsePid![key] = pid;
    }
    pidQ.add(q);
    pidT.add(t);
    parentPid.add(-1);
    parentEc.add(-1);
    if (collectGraph) {
      outEdges!.add(<_RawEdge>[]);
    }
    return pid;
  }

  String reconstructWitness(int endPid) {
    final units = <int>[];
    var cur = endPid;
    while (cur > 0) {
      final ec = parentEc[cur];
      if (ec >= 1) {
        units.add(repUnits[ec]);
      }
      cur = parentPid[cur];
    }
    final len = units.length;
    final forward = Uint16List(len);
    for (var i = 0; i < len; i++) {
      forward[i] = units[len - 1 - i];
    }
    return String.fromCharCodes(forward);
  }

  final startPid = getOrAllocPid(nfa.start, 0);
  var currentLayer = <int>[startPid];

  while (currentLayer.isNotEmpty) {
    // Phase A: Weight-0 epsilon closure at current UTF-16 length d.
    for (var i = 0; i < currentLayer.length; i++) {
      final pid = currentLayer[i];
      final q = pidQ[pid];
      final t = pidT[pid];

      if (q == nfa.accept) {
        if (!targetSpec.isAccept(t)) {
          return SubsetCheckResult(
            isValid: false,
            counterexample: reconstructWitness(pid),
          );
        }
        acceptPids.add(pid);
      }

      if (nfa.kind[q] == _kEps) {
        final o1 = nfa.out1[q];
        if (o1 >= 0) {
          final beforeLen = pidQ.length;
          final toPid = getOrAllocPid(o1, t);
          if (collectGraph) {
            outEdges![pid].add(_RawEdge(toPid, -1));
          }
          if (toPid >= beforeLen) {
            parentPid[toPid] = pid;
            parentEc[toPid] = -1;
            currentLayer.add(toPid);
          }
        }
        final o2 = nfa.out2[q];
        if (o2 >= 0) {
          final beforeLen = pidQ.length;
          final toPid = getOrAllocPid(o2, t);
          if (collectGraph) {
            outEdges![pid].add(_RawEdge(toPid, -1));
          }
          if (toPid >= beforeLen) {
            parentPid[toPid] = pid;
            parentEc[toPid] = -1;
            currentLayer.add(toPid);
          }
        }
      }
    }

    // Phase B: Weight-1 consuming transitions into length d + 1.
    final nextLayer = <int>[];
    for (var i = 0; i < currentLayer.length; i++) {
      final pid = currentLayer[i];
      final q = pidQ[pid];
      if (nfa.kind[q] != _kStep) continue;
      final t = pidT[pid];
      final nq = nfa.out1[q];
      final classes = nfa.classes[q]!;
      final rowOff = t * k;
      for (var ci = 0; ci < classes.length; ci++) {
        final ec = classes[ci];
        final nt = deltaT[rowOff + ec];
        final beforeLen = pidQ.length;
        final toPid = getOrAllocPid(nq, nt);
        if (collectGraph) {
          outEdges![pid].add(_RawEdge(toPid, ec));
        }
        if (toPid >= beforeLen) {
          parentPid[toPid] = pid;
          parentEc[toPid] = ec;
          nextLayer.add(toPid);
        }
      }
    }

    currentLayer = nextLayer;
  }

  final guaranteed64 =
      targetType == CaptureTargetType.intType &&
      _isGuaranteed64BitInt(
        pidCount: pidQ.length,
        pidT: pidT,
        outEdges: outEdges!,
        acceptPids: acceptPids,
        alphabet: alphabet,
      );

  return SubsetCheckResult(
    isValid: true,
    isGuaranteed64BitInt: guaranteed64,
  );
}

/// Returns `true` iff the soundly over-approximated languages of [a] and [b]
/// share at least one string (`L(a) ∩ L(b) != ∅`).
///
/// Throws [RangeError] if [maxDfaStates] `< 1`.
/// Throws [ScannerCompileException] if product exploration exceeds
/// [maxDfaStates].
bool rulesOverlap(
  RegexNode a,
  RegexNode b, {
  required bool unicode,
  bool caseSensitiveA = true,
  bool dotAllA = false,
  bool caseSensitiveB = true,
  bool dotAllB = false,
  int maxDfaStates = 50000,
}) {
  if (maxDfaStates < 1) {
    throw RangeError.value(maxDfaStates, 'maxDfaStates', 'must be >= 1');
  }

  final strippedA = _stripToPlainLanguage(
    lowerRegexToUtf16(
      a,
      unicode: unicode,
      caseSensitive: caseSensitiveA,
      dotAll: dotAllA,
    ),
  );
  if (strippedA is LoweredNever) return false;

  final strippedB = _stripToPlainLanguage(
    lowerRegexToUtf16(
      b,
      unicode: unicode,
      caseSensitive: caseSensitiveB,
      dotAll: dotAllB,
    ),
  );
  if (strippedB is LoweredNever) return false;

  final alphabet = partitionAlphabet(
    <LoweredNode>[strippedA, strippedB],
    unicode: unicode,
  );
  final budget = _nfaBudgetFor(maxDfaStates);
  final nfaA = _buildPlainNfa(strippedA, alphabet, maxNfaStates: budget);
  final nfaB = _buildPlainNfa(strippedB, alphabet, maxNfaStates: budget);
  return _nfasOverlap(nfaA, nfaB, maxStates: maxDfaStates);
}

/// Returns `true` iff some string in `L(prefixRule)` is a strict prefix of some
/// string in `L(longerRule)` (`L(prefixRule) · Σ^+ ∩ L(longerRule) != ∅`),
/// using the soundly over-approximated plain languages.
///
/// Throws [RangeError] if [maxDfaStates] `< 1`.
/// Throws [ScannerCompileException] if product exploration exceeds
/// [maxDfaStates].
bool ruleIsStrictPrefixOf(
  RegexNode prefixRule,
  RegexNode longerRule, {
  required bool unicode,
  bool caseSensitivePrefix = true,
  bool dotAllPrefix = false,
  bool caseSensitiveLonger = true,
  bool dotAllLonger = false,
  int maxDfaStates = 50000,
}) {
  if (maxDfaStates < 1) {
    throw RangeError.value(maxDfaStates, 'maxDfaStates', 'must be >= 1');
  }

  final strippedP = _stripToPlainLanguage(
    lowerRegexToUtf16(
      prefixRule,
      unicode: unicode,
      caseSensitive: caseSensitivePrefix,
      dotAll: dotAllPrefix,
    ),
  );
  if (strippedP is LoweredNever) return false;

  final strippedL = _stripToPlainLanguage(
    lowerRegexToUtf16(
      longerRule,
      unicode: unicode,
      caseSensitive: caseSensitiveLonger,
      dotAll: dotAllLonger,
    ),
  );
  if (strippedL is LoweredNever) return false;

  final alphabet = partitionAlphabet(
    <LoweredNode>[strippedP, strippedL],
    unicode: unicode,
  );
  final budget = _nfaBudgetFor(maxDfaStates);
  final nfaPPlus = _buildPlainNfaWithSigmaPlus(
    strippedP,
    alphabet,
    maxNfaStates: budget,
  );
  final nfaL = _buildPlainNfa(strippedL, alphabet, maxNfaStates: budget);
  return _nfasOverlap(nfaPPlus, nfaL, maxStates: maxDfaStates);
}

/// Returns `true` iff [rule] produces different match outcomes under
/// [MatchPolicy.leftmostFirst] vs [MatchPolicy.longestMatch] on at least one
/// input across any of the 5 `StartContext` lookbehind contexts.
///
/// Handles both non-lookahead rules (via exact 1-bit `eq` lockstep BFS over
/// minimized DFAs) and trailing consuming lookahead rules (`matchEndReg != null`,
/// aligned with Decision #5 & M3a Caveat #2 via exact Compressed-Rank Lockstep
/// Product BFS).
///
/// Throws [RangeError] if [maxTnfaStates] `<= 0` or [maxTdfaStates] `< 1`.
/// Throws [ScannerCompileException] if automaton construction or lockstep
/// exploration exceeds the configured bounds.
bool hasLeftmostLongestConflict(
  RegexNode rule, {
  required bool unicode,
  bool caseSensitive = true,
  bool dotAll = false,
  int maxTnfaStates = 100000,
  int maxTdfaStates = 50000,
}) {
  if (maxTnfaStates <= 0) {
    throw RangeError.value(maxTnfaStates, 'maxTnfaStates', 'must be positive');
  }
  if (maxTdfaStates < 1) {
    throw RangeError.value(maxTdfaStates, 'maxTdfaStates', 'must be >= 1');
  }

  final lowered = lowerRegexToUtf16(
    rule,
    unicode: unicode,
    caseSensitive: caseSensitive,
    dotAll: dotAll,
  );
  // Path A (matchEndReg == null) satisfies Capture Preservation: stripping all
  // captures yields a fast 0-register DFA comparison. Path B (consuming
  // trailing lookahead, matchEndReg != null) breaks Capture Preservation under
  // Decision #5 (candEnd == marker && ruleId <= matchedRule overwrites
  // bestRegs under longestMatch while leftmostFirst keeps the earlier branch's
  // captures), so ALL captures (both outside and inside LoweredLookahead) MUST
  // be preserved whenever consuming lookahead is present.
  final keepCaptures = _containsConsumingLookahead(lowered);
  final effectiveNode = keepCaptures ? lowered : _stripAllCaptures(lowered);
  final alphabet = partitionAlphabet(
    <LoweredNode>[effectiveNode],
    unicode: unicode,
  );
  final tnfa = buildScannerTnfa(
    <LoweredRule>[LoweredRule(id: 0, name: 'rule', root: effectiveNode)],
    alphabet,
    maxTnfaStates: maxTnfaStates,
  );
  if (tnfa.ruleStarts[0] == null) {
    return false;
  }

  final tdfaF = determinizeTnfa(
    tnfa,
    unicode: unicode,
    matchPolicy: MatchPolicy.leftmostFirst,
    maxTdfaStates: maxTdfaStates,
  );
  final tdfaL = determinizeTnfa(
    tnfa,
    unicode: unicode,
    matchPolicy: MatchPolicy.longestMatch,
    maxTdfaStates: maxTdfaStates,
  );

  final hasLookaheadReg =
      tdfaF.rules[0].matchEndReg != null || tdfaL.rules[0].matchEndReg != null;

  if (!hasLookaheadReg) {
    return _hasConflictNoLookaheadReg(
      tdfaF,
      tdfaL,
      maxStates: maxTdfaStates,
    );
  }
  assert(
    keepCaptures,
    'Consuming lookahead detected (matchEndReg != null) without preserving '
    'captures',
  );
  return _hasConflictWithLookaheadReg(
    tdfaF,
    tdfaL,
    maxStates: maxTdfaStates,
  );
}

// ---------------------------------------------------------------------------
// Sound Plain-Language Stripping & Unweighted Plain NFA
// ---------------------------------------------------------------------------

LoweredNode _stripToPlainLanguage(LoweredNode node) {
  switch (node) {
    case LoweredEmpty():
      return const LoweredEmpty();
    case LoweredNever():
      return const LoweredNever();
    case LoweredUnitRange():
      return node;
    case LoweredAssertion():
      return const LoweredEmpty();
    case LoweredCapture(:final body):
      return _stripToPlainLanguage(body);
    case LoweredLookahead(:final body):
      final sb = _stripToPlainLanguage(body);
      return sb is LoweredNever ? const LoweredNever() : const LoweredEmpty();
    case LoweredSequence(:final children):
      final kept = <LoweredNode>[];
      for (final child in children) {
        final sc = _stripToPlainLanguage(child);
        if (sc is LoweredNever) return const LoweredNever();
        if (sc is LoweredEmpty) continue;
        kept.add(sc);
      }
      if (kept.isEmpty) return const LoweredEmpty();
      if (kept.length == 1) return kept[0];
      return LoweredSequence(kept);
    case LoweredAlternation(:final alternatives):
      final kept = <LoweredNode>[];
      for (final alt in alternatives) {
        final sa = _stripToPlainLanguage(alt);
        if (sa is LoweredNever) continue;
        kept.add(sa);
      }
      if (kept.isEmpty) return const LoweredNever();
      if (kept.length == 1) return kept[0];
      return LoweredAlternation(kept);
    case LoweredQuantifier(:final body, :final min, :final max):
      if (max == 0) return const LoweredEmpty();
      final sb = _stripToPlainLanguage(body);
      if (sb is LoweredNever) {
        return min == 0 ? const LoweredEmpty() : const LoweredNever();
      }
      if (sb is LoweredEmpty) return const LoweredEmpty();
      if (min == 1 && max == 1) return sb;
      return LoweredQuantifier(sb, min: min, max: max, greedy: true);
  }
}

bool _containsUnitRange(LoweredNode node) {
  switch (node) {
    case LoweredEmpty():
    case LoweredNever():
    case LoweredAssertion():
      return false;
    case LoweredUnitRange(:final ranges):
      return ranges.isNotEmpty;
    case LoweredCapture(:final body):
    case LoweredLookahead(:final body):
      return _containsUnitRange(body);
    case LoweredSequence(:final children):
      for (final c in children) {
        if (_containsUnitRange(c)) return true;
      }
      return false;
    case LoweredAlternation(:final alternatives):
      for (final a in alternatives) {
        if (_containsUnitRange(a)) return true;
      }
      return false;
    case LoweredQuantifier(:final body, :final max):
      if (max == 0) return false;
      return _containsUnitRange(body);
  }
}

bool _containsConsumingLookahead(LoweredNode node) {
  switch (node) {
    case LoweredEmpty():
    case LoweredNever():
    case LoweredUnitRange():
    case LoweredAssertion():
      return false;
    case LoweredCapture(:final body):
      return _containsConsumingLookahead(body);
    case LoweredLookahead(:final body):
      return _containsUnitRange(body);
    case LoweredSequence(:final children):
      for (final c in children) {
        if (_containsConsumingLookahead(c)) return true;
      }
      return false;
    case LoweredAlternation(:final alternatives):
      for (final a in alternatives) {
        if (_containsConsumingLookahead(a)) return true;
      }
      return false;
    case LoweredQuantifier(:final body, :final max):
      if (max == 0) return false;
      return _containsConsumingLookahead(body);
  }
}

LoweredNode _stripAllCaptures(LoweredNode node) {
  switch (node) {
    case LoweredEmpty():
    case LoweredNever():
    case LoweredUnitRange():
    case LoweredAssertion():
      return node;
    case LoweredCapture(:final body):
      return _stripAllCaptures(body);
    case LoweredLookahead(:final body):
      return LoweredLookahead(_stripAllCaptures(body));
    case LoweredSequence(:final children):
      return LoweredSequence(<LoweredNode>[
        for (final c in children) _stripAllCaptures(c),
      ]);
    case LoweredAlternation(:final alternatives):
      return LoweredAlternation(<LoweredNode>[
        for (final a in alternatives) _stripAllCaptures(a),
      ]);
    case LoweredQuantifier(:final body, :final min, :final max, :final greedy):
      return LoweredQuantifier(
        _stripAllCaptures(body),
        min: min,
        max: max,
        greedy: greedy,
      );
  }
}

const int _kAccept = 0;
const int _kEps = 1;
const int _kStep = 2;

final class _PlainNfa {
  _PlainNfa({
    required this.kind,
    required this.out1,
    required this.out2,
    required this.classes,
    required this.start,
    required this.accept,
  });

  final Uint8List kind;
  final Int32List out1;
  final Int32List out2;
  final List<Int32List?> classes;
  final int start;
  final int accept;

  int get stateCount => kind.length;
}

int _nfaBudgetFor(int maxDfaStates) {
  if (maxDfaStates > 0x0FFFFFFF) return 0x3FFFFFFF;
  final scaled = maxDfaStates * 4;
  return scaled < 100000 ? 100000 : scaled;
}

_PlainNfa _buildPlainNfa(
  LoweredNode root,
  AlphabetPartition alphabet, {
  required int maxNfaStates,
  Int32List? ecOrderRank,
}) {
  final builder = _PlainNfaBuilder(
    alphabet,
    maxNfaStates: maxNfaStates,
    ecOrderRank: ecOrderRank,
  );
  final accept = builder.allocAccept();
  final start = builder.emit(root, accept);
  return builder.finish(start: start, accept: accept);
}

_PlainNfa _buildPlainNfaWithSigmaPlus(
  LoweredNode prefixRoot,
  AlphabetPartition alphabet, {
  required int maxNfaStates,
}) {
  final builder = _PlainNfaBuilder(alphabet, maxNfaStates: maxNfaStates);
  final accept = builder.allocAccept();
  final allClasses = Int32List(alphabet.classCount - 1);
  for (var ec = 1; ec < alphabet.classCount; ec++) {
    allClasses[ec - 1] = ec;
  }
  final afterFirst = builder.allocEps(-1, accept);
  final loopStep = builder.allocStepWithClasses(allClasses, afterFirst);
  builder.setOut1(afterFirst, loopStep);
  final firstStep = builder.allocStepWithClasses(allClasses, afterFirst);
  final start = builder.emit(prefixRoot, firstStep);
  return builder.finish(start: start, accept: accept);
}

final class _PlainNfaBuilder {
  _PlainNfaBuilder(
    this.alphabet, {
    required this.maxNfaStates,
    this.ecOrderRank,
  });

  final AlphabetPartition alphabet;
  final int maxNfaStates;
  final Int32List? ecOrderRank;

  final List<int> _kind = <int>[];
  final List<int> _out1 = <int>[];
  final List<int> _out2 = <int>[];
  final List<Int32List?> _classes = <Int32List?>[];
  final Map<LoweredUnitRange, Int32List> _classCache =
      Map<LoweredUnitRange, Int32List>.identity();

  int _allocState(int kind, int out1, int out2, Int32List? classes) {
    final id = _kind.length;
    if (id >= maxNfaStates) {
      throw ScannerCompileException(
        'Plain NFA state count exceeded bound ($maxNfaStates)',
      );
    }
    _kind.add(kind);
    _out1.add(out1);
    _out2.add(out2);
    _classes.add(classes);
    return id;
  }

  int allocAccept() => _allocState(_kAccept, -1, -1, null);

  int allocEps(int o1, int o2) => _allocState(_kEps, o1, o2, null);

  void setOut1(int stateId, int target) {
    _out1[stateId] = target;
  }

  int allocStepWithClasses(Int32List classes, int exit) =>
      _allocState(_kStep, exit, -1, classes);

  Int32List _classesFor(LoweredUnitRange node) {
    final cached = _classCache[node];
    if (cached != null) return cached;
    final list = alphabet.classesForRanges(node.ranges);
    final rank = ecOrderRank;
    if (rank != null && list.length > 1) {
      list.sort((a, b) => rank[a].compareTo(rank[b]));
    }
    final result = Int32List.fromList(list);
    _classCache[node] = result;
    return result;
  }

  int emit(LoweredNode node, int exit) {
    switch (node) {
      case LoweredEmpty():
        return exit;
      case LoweredNever():
        // Unreachable dead state (no outgoing edges, not accept).
        return allocEps(-1, -1);
      case LoweredUnitRange():
        final classes = _classesFor(node);
        if (classes.isEmpty) return allocEps(-1, -1);
        return allocStepWithClasses(classes, exit);
      case LoweredSequence(:final children):
        var cur = exit;
        for (var i = children.length - 1; i >= 0; i--) {
          cur = emit(children[i], cur);
        }
        return cur;
      case LoweredAlternation(:final alternatives):
        return _emitBalancedAlt(alternatives, 0, alternatives.length, exit);
      case LoweredQuantifier(:final body, :final min, :final max):
        var cur = exit;
        if (max == null) {
          final loopEps = allocEps(-1, exit);
          final bodyStart = emit(body, loopEps);
          _out1[loopEps] = bodyStart;
          cur = loopEps;
        } else {
          final optCount = max - min;
          for (var i = 0; i < optCount; i++) {
            final bodyStart = emit(body, cur);
            cur = allocEps(bodyStart, exit);
          }
        }
        for (var i = 0; i < min; i++) {
          cur = emit(body, cur);
        }
        return cur;
      case LoweredCapture(:final body):
        return emit(body, exit);
      case LoweredAssertion():
      case LoweredLookahead():
        return exit;
    }
  }

  int _emitBalancedAlt(
    List<LoweredNode> alts,
    int lo,
    int hi,
    int exit,
  ) {
    final len = hi - lo;
    if (len == 1) return emit(alts[lo], exit);
    final mid = lo + (len >> 1);
    final left = _emitBalancedAlt(alts, lo, mid, exit);
    final right = _emitBalancedAlt(alts, mid, hi, exit);
    return allocEps(left, right);
  }

  _PlainNfa finish({required int start, required int accept}) => _PlainNfa(
    kind: Uint8List.fromList(_kind),
    out1: Int32List.fromList(_out1),
    out2: Int32List.fromList(_out2),
    classes: _classes,
    start: start,
    accept: accept,
  );
}

// ---------------------------------------------------------------------------
// Complete Zero-Whitespace Target DFAs: D_int (12 states) & D_double (20 states)
// ---------------------------------------------------------------------------

final class _TargetDfaSpec {
  const _TargetDfaSpec({
    required this.stateCount,
    required this.isAccept,
    required this.step,
  });

  final int stateCount;
  final bool Function(int state) isAccept;
  final int Function(int state, int codeUnit) step;
}

// D_int states:
const int _intStart = 0;
const int _intPosSign = 1;
const int _intNegSign = 2;
const int _intPosZero = 3;
const int _intPosDec = 4;
const int _intNegZero = 5;
const int _intNegDec = 6;
const int _intPosHexPrefix = 7;
const int _intNegHexPrefix = 8;
const int _intPosHex = 9;
const int _intNegHex = 10;
const int _intDead = 11;

bool _isIntAccept(int state) =>
    state == _intPosZero ||
    state == _intPosDec ||
    state == _intNegZero ||
    state == _intNegDec ||
    state == _intPosHex ||
    state == _intNegHex;

bool _isNegIntState(int state) =>
    state == _intNegSign ||
    state == _intNegZero ||
    state == _intNegDec ||
    state == _intNegHexPrefix ||
    state == _intNegHex;

bool _isAsciiDigit(int cu) => cu >= 0x30 && cu <= 0x39;

bool _isAsciiHexDigit(int cu) =>
    (cu >= 0x30 && cu <= 0x39) ||
    (cu >= 0x41 && cu <= 0x46) ||
    (cu >= 0x61 && cu <= 0x66);

int _stepIntDfa(int state, int cu) {
  switch (state) {
    case _intStart:
      if (cu == 0x2B) return _intPosSign; // '+'
      if (cu == 0x2D) return _intNegSign; // '-'
      if (cu == 0x30) return _intPosZero; // '0'
      if (cu >= 0x31 && cu <= 0x39) return _intPosDec;
      return _intDead;
    case _intPosSign:
      if (cu == 0x30) return _intPosZero;
      if (cu >= 0x31 && cu <= 0x39) return _intPosDec;
      return _intDead;
    case _intNegSign:
      if (cu == 0x30) return _intNegZero;
      if (cu >= 0x31 && cu <= 0x39) return _intNegDec;
      return _intDead;
    case _intPosZero:
      if (_isAsciiDigit(cu)) return _intPosDec;
      if (cu == 0x78 || cu == 0x58) return _intPosHexPrefix; // 'x' / 'X'
      return _intDead;
    case _intPosDec:
      return _isAsciiDigit(cu) ? _intPosDec : _intDead;
    case _intNegZero:
      if (_isAsciiDigit(cu)) return _intNegDec;
      if (cu == 0x78 || cu == 0x58) return _intNegHexPrefix;
      return _intDead;
    case _intNegDec:
      return _isAsciiDigit(cu) ? _intNegDec : _intDead;
    case _intPosHexPrefix:
    case _intPosHex:
      return _isAsciiHexDigit(cu) ? _intPosHex : _intDead;
    case _intNegHexPrefix:
    case _intNegHex:
      return _isAsciiHexDigit(cu) ? _intNegHex : _intDead;
    default:
      return _intDead;
  }
}

const _TargetDfaSpec _intTargetSpec = _TargetDfaSpec(
  stateCount: 12,
  isAccept: _isIntAccept,
  step: _stepIntDfa,
);

final List<LoweredNode> _intBoundaryNodes = <LoweredNode>[
  LoweredUnitRange(<UnitRange>[const UnitRange.single(0x2B)]), // '+'
  LoweredUnitRange(<UnitRange>[const UnitRange.single(0x2D)]), // '-'
  LoweredUnitRange(<UnitRange>[const UnitRange.single(0x30)]), // '0'
  LoweredUnitRange(<UnitRange>[const UnitRange(0x31, 0x3A)]), // '1'..'9'
  LoweredUnitRange(<UnitRange>[const UnitRange(0x41, 0x47)]), // 'A'..'F'
  LoweredUnitRange(<UnitRange>[const UnitRange.single(0x58)]), // 'X'
  LoweredUnitRange(<UnitRange>[const UnitRange(0x61, 0x67)]), // 'a'..'f'
  LoweredUnitRange(<UnitRange>[const UnitRange.single(0x78)]), // 'x'
];

// D_double states:
const int _dblStart = 0;
const int _dblSign = 1;
const int _dblIntPart = 2;
const int _dblDotOnly = 3;
const int _dblFracPart = 4;
const int _dblExpMark = 5;
const int _dblExpSign = 6;
const int _dblExpDigits = 7;
const int _dblInfI = 8;
const int _dblInfIn = 9;
const int _dblInfInf = 10;
const int _dblInfInfi = 11;
const int _dblInfInfin = 12;
const int _dblInfInfini = 13;
const int _dblInfInfinit = 14;
const int _dblInfDone = 15;
const int _dblNanN = 16;
const int _dblNanNa = 17;
const int _dblNanDone = 18;
const int _dblDead = 19;

bool _isDoubleAccept(int state) =>
    state == _dblIntPart ||
    state == _dblFracPart ||
    state == _dblExpDigits ||
    state == _dblInfDone ||
    state == _dblNanDone;

int _stepDoubleDfa(int state, int cu) {
  switch (state) {
    case _dblStart:
      if (cu == 0x2B || cu == 0x2D) return _dblSign;
      if (_isAsciiDigit(cu)) return _dblIntPart;
      if (cu == 0x2E) return _dblDotOnly;
      if (cu == 0x49) return _dblInfI; // 'I'
      if (cu == 0x4E) return _dblNanN; // 'N'
      return _dblDead;
    case _dblSign:
      if (_isAsciiDigit(cu)) return _dblIntPart;
      if (cu == 0x2E) return _dblDotOnly;
      if (cu == 0x49) return _dblInfI;
      if (cu == 0x4E) return _dblNanN;
      return _dblDead;
    case _dblIntPart:
      if (_isAsciiDigit(cu)) return _dblIntPart;
      if (cu == 0x2E) return _dblFracPart;
      if (cu == 0x65 || cu == 0x45) return _dblExpMark;
      return _dblDead;
    case _dblDotOnly:
      return _isAsciiDigit(cu) ? _dblFracPart : _dblDead;
    case _dblFracPart:
      if (_isAsciiDigit(cu)) return _dblFracPart;
      if (cu == 0x65 || cu == 0x45) return _dblExpMark;
      return _dblDead;
    case _dblExpMark:
      if (cu == 0x2B || cu == 0x2D) return _dblExpSign;
      if (_isAsciiDigit(cu)) return _dblExpDigits;
      return _dblDead;
    case _dblExpSign:
    case _dblExpDigits:
      return _isAsciiDigit(cu) ? _dblExpDigits : _dblDead;
    case _dblInfI:
      return cu == 0x6E ? _dblInfIn : _dblDead; // 'n'
    case _dblInfIn:
      return cu == 0x66 ? _dblInfInf : _dblDead; // 'f'
    case _dblInfInf:
      return cu == 0x69 ? _dblInfInfi : _dblDead; // 'i'
    case _dblInfInfi:
      return cu == 0x6E ? _dblInfInfin : _dblDead; // 'n'
    case _dblInfInfin:
      return cu == 0x69 ? _dblInfInfini : _dblDead; // 'i'
    case _dblInfInfini:
      return cu == 0x74 ? _dblInfInfinit : _dblDead; // 't'
    case _dblInfInfinit:
      return cu == 0x79 ? _dblInfDone : _dblDead; // 'y'
    case _dblNanN:
      return cu == 0x61 ? _dblNanNa : _dblDead; // 'a'
    case _dblNanNa:
      return cu == 0x4E ? _dblNanDone : _dblDead; // 'N'
    default:
      return _dblDead;
  }
}

const _TargetDfaSpec _doubleTargetSpec = _TargetDfaSpec(
  stateCount: 20,
  isAccept: _isDoubleAccept,
  step: _stepDoubleDfa,
);

final List<LoweredNode> _doubleBoundaryNodes = <LoweredNode>[
  LoweredUnitRange(<UnitRange>[const UnitRange.single(0x2B)]), // '+'
  LoweredUnitRange(<UnitRange>[const UnitRange.single(0x2D)]), // '-'
  LoweredUnitRange(<UnitRange>[const UnitRange.single(0x2E)]), // '.'
  LoweredUnitRange(<UnitRange>[const UnitRange(0x30, 0x3A)]), // '0'..'9'
  LoweredUnitRange(<UnitRange>[const UnitRange.single(0x45)]), // 'E'
  LoweredUnitRange(<UnitRange>[const UnitRange.single(0x49)]), // 'I'
  LoweredUnitRange(<UnitRange>[const UnitRange.single(0x4E)]), // 'N'
  LoweredUnitRange(<UnitRange>[const UnitRange.single(0x61)]), // 'a'
  LoweredUnitRange(<UnitRange>[const UnitRange.single(0x65)]), // 'e'
  LoweredUnitRange(<UnitRange>[const UnitRange.single(0x66)]), // 'f'
  LoweredUnitRange(<UnitRange>[const UnitRange.single(0x69)]), // 'i'
  LoweredUnitRange(<UnitRange>[const UnitRange.single(0x6E)]), // 'n'
  LoweredUnitRange(<UnitRange>[const UnitRange.single(0x74)]), // 't'
  LoweredUnitRange(<UnitRange>[const UnitRange.single(0x79)]), // 'y'
];

// ---------------------------------------------------------------------------
// Deterministic Readable Representative Selection
// ---------------------------------------------------------------------------

void _computeReadableClassOrder(
  AlphabetPartition alphabet,
  Int32List repUnits,
  Int32List ecOrderRank,
) {
  final k = alphabet.classCount;
  final tier = Int32List(k);

  for (var ec = 1; ec < k; ec++) {
    final (u, t) = _readableRepresentative(alphabet.rangesForClass(ec));
    repUnits[ec] = u;
    tier[ec] = t;
  }

  final order = <int>[for (var ec = 1; ec < k; ec++) ec]
    ..sort((a, b) {
      final tc = tier[a].compareTo(tier[b]);
      if (tc != 0) return tc;
      return repUnits[a].compareTo(repUnits[b]);
    });

  for (var i = 0; i < order.length; i++) {
    ecOrderRank[order[i]] = i;
  }
}

(int, int) _readableRepresentative(List<UnitRange> ranges) {
  final lower = _smallestInIntersection(ranges, 0x61, 0x7B); // 'a'..'z'
  if (lower >= 0) return (lower, 0);
  final upper = _smallestInIntersection(ranges, 0x41, 0x5B); // 'A'..'Z'
  if (upper >= 0) return (upper, 1);
  final digit = _smallestInIntersection(ranges, 0x30, 0x3A); // '0'..'9'
  if (digit >= 0) return (digit, 2);
  final space = _smallestInIntersection(ranges, 0x20, 0x21); // ' '
  if (space >= 0) return (space, 3);
  final printable = _smallestInIntersection(ranges, 0x21, 0x7F);
  if (printable >= 0) return (printable, 4);
  return (ranges.first.start, 5);
}

int _smallestInIntersection(List<UnitRange> ranges, int lo, int hi) {
  for (var i = 0; i < ranges.length; i++) {
    final r = ranges[i];
    if (r.end <= lo) continue;
    if (r.start >= hi) break;
    return r.start > lo ? r.start : lo;
  }
  return -1;
}

// ---------------------------------------------------------------------------
// Exact Static 64-Bit Signed Integer Proof (Iterative Tarjan SCC + BigInt DP)
// ---------------------------------------------------------------------------

final BigInt _kMaxPosInt64 = BigInt.parse('9223372036854775807'); // 2^63 - 1
final BigInt _kMaxNegMagInt64 = BigInt.parse('9223372036854775808'); // 2^63
final BigInt _kBig10 = BigInt.from(10);
final BigInt _kBig16 = BigInt.from(16);

final class _RawEdge {
  const _RawEdge(this.to, this.ec);

  final int to;
  final int ec; // -1 for epsilon, >= 1 for equivalence class.
}

enum _IntEdgeKind { eps, zeroReset, decDigit, hexDigit }

final class _IntEdge {
  const _IntEdge(this.to, this.kind, this.maxDigit);

  final int to;
  final _IntEdgeKind kind;
  final int maxDigit;
}

bool _isGuaranteed64BitInt({
  required int pidCount,
  required List<int> pidT,
  required List<List<_RawEdge>> outEdges,
  required List<int> acceptPids,
  required AlphabetPartition alphabet,
}) {
  if (acceptPids.isEmpty) return true;

  // 1. Co-reachability trimming (backward BFS from acceptPids).
  final revAdj = List<List<int>>.generate(pidCount, (_) => <int>[]);
  for (var u = 0; u < pidCount; u++) {
    final edges = outEdges[u];
    for (var i = 0; i < edges.length; i++) {
      revAdj[edges[i].to].add(u);
    }
  }

  final coReach = Uint8List(pidCount);
  final bQueue = <int>[];
  for (final a in acceptPids) {
    if (coReach[a] == 0) {
      coReach[a] = 1;
      bQueue.add(a);
    }
  }
  var bCursor = 0;
  while (bCursor < bQueue.length) {
    final v = bQueue[bCursor++];
    final preds = revAdj[v];
    for (var i = 0; i < preds.length; i++) {
      final p = preds[i];
      if (coReach[p] == 0) {
        coReach[p] = 1;
        bQueue.add(p);
      }
    }
  }
  if (coReach[0] == 0) return true;

  // Compact co-reachable nodes to dense 0..nTrim-1.
  final oldToTrim = Int32List(pidCount)..fillRange(0, pidCount, -1);
  final trimOldIds = <int>[];
  for (var u = 0; u < pidCount; u++) {
    if (coReach[u] != 0) {
      oldToTrim[u] = trimOldIds.length;
      trimOldIds.add(u);
    }
  }
  final nTrim = trimOldIds.length;
  final trimT = Int32List(nTrim);
  for (var i = 0; i < nTrim; i++) {
    trimT[i] = pidT[trimOldIds[i]];
  }
  final startTrim = oldToTrim[0];

  // Precompute max decimal & hex digit per equivalence class.
  final k = alphabet.classCount;
  final maxDecDigit = Int32List(k);
  final maxHexDigit = Int32List(k);
  for (var ec = 1; ec < k; ec++) {
    final ranges = alphabet.rangesForClass(ec);
    var md = 0;
    var mh = 0;
    for (var i = 0; i < ranges.length; i++) {
      final hi = ranges[i].end - 1;
      if (hi >= 0x30 && hi <= 0x39) {
        final d = hi - 0x30;
        if (d > md) md = d;
        if (d > mh) mh = d;
      } else if (hi >= 0x41 && hi <= 0x46) {
        final h = hi - 0x41 + 10;
        if (h > mh) mh = h;
      } else if (hi >= 0x61 && hi <= 0x66) {
        final h = hi - 0x61 + 10;
        if (h > mh) mh = h;
      }
    }
    maxDecDigit[ec] = md;
    maxHexDigit[ec] = mh;
  }

  final trimOut = List<List<_IntEdge>>.generate(nTrim, (u) {
    final oldU = trimOldIds[u];
    final raw = outEdges[oldU];
    final result = <_IntEdge>[];
    for (var i = 0; i < raw.length; i++) {
      final e = raw[i];
      final v = oldToTrim[e.to];
      if (v < 0) continue;
      if (e.ec < 0) {
        result.add(_IntEdge(v, _IntEdgeKind.eps, 0));
      } else {
        final tv = trimT[v];
        if (tv == _intPosSign ||
            tv == _intNegSign ||
            tv == _intPosHexPrefix ||
            tv == _intNegHexPrefix) {
          result.add(_IntEdge(v, _IntEdgeKind.zeroReset, 0));
        } else if (tv == _intPosZero ||
            tv == _intPosDec ||
            tv == _intNegZero ||
            tv == _intNegDec) {
          result.add(_IntEdge(v, _IntEdgeKind.decDigit, maxDecDigit[e.ec]));
        } else {
          result.add(_IntEdge(v, _IntEdgeKind.hexDigit, maxHexDigit[e.ec]));
        }
      }
    }
    return result;
  });

  // 2. Iterative Tarjan SCC (reverse topological order in `comps`).
  final index = Int32List(nTrim)..fillRange(0, nTrim, -1);
  final low = Int32List(nTrim);
  final onStack = Uint8List(nTrim);
  final compOf = Int32List(nTrim);
  final comps = <List<int>>[];
  final tarjanStack = <int>[];
  final callNode = <int>[];
  final callEdge = <int>[];
  var nextIndex = 0;

  for (var root = 0; root < nTrim; root++) {
    if (index[root] != -1) continue;
    index[root] = low[root] = nextIndex++;
    tarjanStack.add(root);
    onStack[root] = 1;
    callNode.add(root);
    callEdge.add(0);

    while (callNode.isNotEmpty) {
      final u = callNode.last;
      final ei = callEdge.last;
      final edges = trimOut[u];
      if (ei < edges.length) {
        callEdge[callEdge.length - 1] = ei + 1;
        final v = edges[ei].to;
        if (index[v] == -1) {
          index[v] = low[v] = nextIndex++;
          tarjanStack.add(v);
          onStack[v] = 1;
          callNode.add(v);
          callEdge.add(0);
        } else if (onStack[v] != 0) {
          if (index[v] < low[u]) {
            low[u] = index[v];
          }
        }
      } else {
        callNode.removeLast();
        callEdge.removeLast();
        if (low[u] == index[u]) {
          final cid = comps.length;
          final comp = <int>[];
          while (true) {
            final w = tarjanStack.removeLast();
            onStack[w] = 0;
            compOf[w] = cid;
            comp.add(w);
            if (w == u) break;
          }
          comps.add(comp);
        }
        if (callNode.isNotEmpty) {
          final parent = callNode.last;
          if (low[u] < low[parent]) {
            low[parent] = low[u];
          }
        }
      }
    }
  }

  // 3. Forward topological BigInt DP over SCC DAG (comps.length - 1 down to 0).
  BigInt capFor(int u) =>
      _isNegIntState(trimT[u]) ? _kMaxNegMagInt64 : _kMaxPosInt64;

  BigInt applyEdge(BigInt mag, _IntEdge e) {
    switch (e.kind) {
      case _IntEdgeKind.eps:
        return mag;
      case _IntEdgeKind.zeroReset:
        return BigInt.zero;
      case _IntEdgeKind.decDigit:
        return mag * _kBig10 + BigInt.from(e.maxDigit);
      case _IntEdgeKind.hexDigit:
        return mag * _kBig16 + BigInt.from(e.maxDigit);
    }
  }

  final maxMag = List<BigInt?>.filled(nTrim, null);
  maxMag[startTrim] = BigInt.zero;

  for (var c = comps.length - 1; c >= 0; c--) {
    final comp = comps[c];
    BigInt? maxIn;
    for (var i = 0; i < comp.length; i++) {
      final m = maxMag[comp[i]];
      if (m != null && (maxIn == null || m > maxIn)) {
        maxIn = m;
      }
    }
    if (maxIn == null) continue;

    var isCycle = comp.length > 1;
    if (!isCycle) {
      final u = comp[0];
      final edges = trimOut[u];
      for (var i = 0; i < edges.length; i++) {
        if (edges[i].to == u) {
          isCycle = true;
          break;
        }
      }
    }

    if (!isCycle) {
      final u = comp[0];
      if (maxIn > capFor(u)) return false;
      final edges = trimOut[u];
      for (var i = 0; i < edges.length; i++) {
        final e = edges[i];
        final cand = applyEdge(maxIn, e);
        if (cand > capFor(e.to)) return false;
        final prev = maxMag[e.to];
        if (prev == null || cand > prev) {
          maxMag[e.to] = cand;
        }
      }
    } else {
      var hasInternalConsuming = false;
      var maxInternalDigit = 0;
      for (var i = 0; i < comp.length; i++) {
        final u = comp[i];
        final edges = trimOut[u];
        for (var j = 0; j < edges.length; j++) {
          final e = edges[j];
          if (compOf[e.to] != c) continue;
          if (e.kind != _IntEdgeKind.eps) {
            hasInternalConsuming = true;
            if (e.maxDigit > maxInternalDigit) {
              maxInternalDigit = e.maxDigit;
            }
          }
        }
      }

      if (hasInternalConsuming) {
        // Any consuming cycle reachable with magnitude > 0 or containing any
        // non-zero digit grows unboundedly to infinity on co-reachable paths.
        if (maxIn > BigInt.zero || maxInternalDigit > 0) {
          return false;
        }
        for (var i = 0; i < comp.length; i++) {
          maxMag[comp[i]] = BigInt.zero;
        }
      } else {
        if (maxIn > capFor(comp[0])) return false;
        for (var i = 0; i < comp.length; i++) {
          maxMag[comp[i]] = maxIn;
        }
      }

      // Relax all cross-SCC outgoing edges.
      for (var i = 0; i < comp.length; i++) {
        final u = comp[i];
        final uMag = maxMag[u]!;
        final edges = trimOut[u];
        for (var j = 0; j < edges.length; j++) {
          final e = edges[j];
          if (compOf[e.to] == c) continue;
          final cand = applyEdge(uMag, e);
          if (cand > capFor(e.to)) return false;
          final prev = maxMag[e.to];
          if (prev == null || cand > prev) {
            maxMag[e.to] = cand;
          }
        }
      }
    }
  }

  return true;
}

// ---------------------------------------------------------------------------
// Polynomial Layered 0-1 NFA x NFA Overlap BFS
// ---------------------------------------------------------------------------

bool _nfasOverlap(_PlainNfa nfaA, _PlainNfa nfaB, {required int maxStates}) {
  final lenA = nfaA.stateCount;
  final lenB = nfaB.stateCount;
  final denseTotal = lenA * lenB;
  final useDense = denseTotal <= 262144;
  final denseVisited = useDense ? Uint8List(denseTotal) : null;
  final sparseVisited = useDense ? null : <int>{};
  var visitedCount = 0;

  bool markVisited(int qA, int qB) {
    final key = qA * lenB + qB;
    if (useDense) {
      if (denseVisited![key] != 0) return false;
      denseVisited[key] = 1;
    } else {
      if (!sparseVisited!.add(key)) return false;
    }
    visitedCount++;
    if (visitedCount > maxStates) {
      throw ScannerCompileException(
        'NFA overlap product state count exceeded maxDfaStates ($maxStates)',
      );
    }
    return true;
  }

  markVisited(nfaA.start, nfaB.start);
  var curA = <int>[nfaA.start];
  var curB = <int>[nfaB.start];

  while (curA.isNotEmpty) {
    // Phase A: Weight-0 epsilon closure on either NFA.
    for (var i = 0; i < curA.length; i++) {
      final qA = curA[i];
      final qB = curB[i];
      if (qA == nfaA.accept && qB == nfaB.accept) {
        return true;
      }
      if (nfaA.kind[qA] == _kEps) {
        final o1 = nfaA.out1[qA];
        if (o1 >= 0 && markVisited(o1, qB)) {
          curA.add(o1);
          curB.add(qB);
        }
        final o2 = nfaA.out2[qA];
        if (o2 >= 0 && markVisited(o2, qB)) {
          curA.add(o2);
          curB.add(qB);
        }
      }
      if (nfaB.kind[qB] == _kEps) {
        final o1 = nfaB.out1[qB];
        if (o1 >= 0 && markVisited(qA, o1)) {
          curA.add(qA);
          curB.add(o1);
        }
        final o2 = nfaB.out2[qB];
        if (o2 >= 0 && markVisited(qA, o2)) {
          curA.add(qA);
          curB.add(o2);
        }
      }
    }

    // Phase B: Synchronous consuming step where both NFAs share >= 1 class.
    final nextA = <int>[];
    final nextB = <int>[];
    for (var i = 0; i < curA.length; i++) {
      final qA = curA[i];
      final qB = curB[i];
      if (nfaA.kind[qA] != _kStep || nfaB.kind[qB] != _kStep) continue;
      if (_sortedInt32ListsIntersect(nfaA.classes[qA]!, nfaB.classes[qB]!)) {
        final nA = nfaA.out1[qA];
        final nB = nfaB.out1[qB];
        if (markVisited(nA, nB)) {
          nextA.add(nA);
          nextB.add(nB);
        }
      }
    }
    curA = nextA;
    curB = nextB;
  }

  return false;
}

bool _sortedInt32ListsIntersect(Int32List a, Int32List b) {
  var i = 0;
  var j = 0;
  while (i < a.length && j < b.length) {
    final va = a[i];
    final vb = b[j];
    if (va == vb) return true;
    if (va < vb) {
      i++;
    } else {
      j++;
    }
  }
  return false;
}

// ---------------------------------------------------------------------------
// Exact Single-Rule leftmostFirst vs longestMatch Conflict Check
// ---------------------------------------------------------------------------

/// Path A: Non-lookahead & assertion-only trailing lookahead rules (0 registers).
bool _hasConflictNoLookaheadReg(
  Tdfa tdfaF,
  Tdfa tdfaL, {
  required int maxStates,
}) {
  final minF = minimizeTdfa(tdfaF);
  final minL = minimizeTdfa(tdfaL);
  final statesF = minF.states;
  final statesL = minL.states;
  final nF = statesF.length;
  final nL = statesL.length;
  final k = minF.alphabet.classCount;

  final strideL = nL + 1;
  final denseTotal = (nF + 1) * strideL * 2;
  final useDense = denseTotal <= 262144;
  final denseVis = useDense ? Uint8List(denseTotal) : null;
  final sparseVis = useDense ? null : <int>{};
  var visitedCount = 0;

  final queueF = <int>[];
  final queueL = <int>[];
  final queueEq = <int>[];

  void enqueue(int sF, int sL, int eq) {
    final key = ((sF * strideL) + sL) * 2 + eq;
    if (useDense) {
      if (denseVis![key] != 0) return;
      denseVis[key] = 1;
    } else {
      if (!sparseVis!.add(key)) return;
    }
    visitedCount++;
    if (visitedCount > maxStates) {
      throw ScannerCompileException(
        'Leftmost/longest lockstep product exceeded maxTdfaStates ($maxStates)',
      );
    }
    queueF.add(sF);
    queueL.add(sL);
    queueEq.add(eq);
  }

  final startsF = <(int, int)>[
    (minF.startStates.startOfInput, minL.startStates.startOfInput),
    (
      minF.startStates.afterLineTerminator,
      minL.startStates.afterLineTerminator,
    ),
    (minF.startStates.afterWord, minL.startStates.afterWord),
    (
      minF.startStates.afterUnicodeIgnoreCaseWord,
      minL.startStates.afterUnicodeIgnoreCaseWord,
    ),
    (minF.startStates.afterLeadSurrogate, minL.startStates.afterLeadSurrogate),
    (minF.startStates.afterNonWord, minL.startStates.afterNonWord),
  ];
  for (final (sF0, sL0) in startsF) {
    enqueue(sF0, sL0, 1);
  }

  var cursor = 0;
  while (cursor < queueF.length) {
    final sF = queueF[cursor];
    final sL = queueL[cursor];
    final eq = queueEq[cursor];
    cursor++;

    final stF = sF < nF ? statesF[sF] : null;
    final stL = sL < nL ? statesL[sL] : null;

    // EOF check at current position.
    final eofF =
        stF != null && (stF.acceptRule != null || stF.eofAcceptRule != null);
    final eofL =
        stL != null && (stL.acceptRule != null || stL.eofAcceptRule != null);
    if (eofF != eofL || (!eofF && !eofL && eq == 0)) {
      return true;
    }

    // Step across every non-EOF equivalence class 1..K-1.
    for (var ec = 1; ec < k; ec++) {
      final tF = stF?.transitionFor(ec);
      final tL = stL?.transitionFor(ec);

      final accF =
          stF != null &&
          (stF.acceptRule != null || tF?.lookaheadAcceptRule != null);
      final accL =
          stL != null &&
          (stL.acceptRule != null || tL?.lookaheadAcceptRule != null);

      final int eqNext;
      if (accF && accL) {
        eqNext = 1;
      } else if (!accF && !accL) {
        eqNext = eq;
      } else {
        eqNext = 0;
      }

      final nextF = tF?.to ?? nF;
      final nextL = tL?.to ?? nL;

      if (nextF == nF && nextL == nL) {
        if (eqNext == 0) return true;
        continue;
      }
      enqueue(nextF, nextL, eqNext);
    }
  }

  return false;
}

/// Path B: Trailing consuming lookahead (`matchEndReg != null`, Decision #5 &
/// M3a Caveat #2) via Exact Compressed-Rank Lockstep Product BFS.
bool _hasConflictWithLookaheadReg(
  Tdfa tdfaF,
  Tdfa tdfaL, {
  required int maxStates,
}) {
  analyzeFallbacksAndDiagnostics(
    tdfaF,
    allowEmptyMatch: true,
    checkShadowing: false,
  );
  final optF = allocateRegisters(tdfaF, minimizeAfter: true);

  analyzeFallbacksAndDiagnostics(
    tdfaL,
    allowEmptyMatch: true,
    checkShadowing: false,
  );
  final optL = allocateRegisters(tdfaL, minimizeAfter: true);

  final statesF = optF.states;
  final statesL = optL.states;
  final nF = statesF.length;
  final nL = statesL.length;
  final cmdsF = optF.tagCommands;
  final cmdsL = optL.tagCommands;
  final k = optF.alphabet.classCount;

  final regCountF = optF.registerCount;
  final regCountL = optL.registerCount;
  final meF = optF.rules[0].matchEndReg;
  final meL = optL.rules[0].matchEndReg;
  final capsF = optF.rules[0].captures;
  final capsL = optL.rules[0].captures;
  final capCount = capsL.length;
  final capSlots = capCount * 2;

  // Flat rank-vector layout:
  //   [0 .. regCountF - 1]              : regsF
  //   [offMarkerF]                      : markerF (or frozen finalEndF if sF == nF)
  //   [offFrozenCapF .. +capSlots - 1]  : frozenCapF (used once sF == nF)
  //   [offRegsL .. +regCountL - 1]      : regsL
  //   [offMarkerL]                      : markerL (effective bestEnd of optL)
  //   [offBestCapL .. +capSlots - 1]    : bestCapL (snapshotted captures of optL)
  //   [offCurRank]                      : curRank (compressed current pos)
  final offMarkerF = regCountF;
  final offFrozenCapF = offMarkerF + 1;
  final offRegsL = offFrozenCapF + capSlots;
  final offMarkerL = offRegsL + regCountL;
  final offBestCapL = offMarkerL + 1;
  final offCurRank = offBestCapL + capSlots;
  final vecLen = offCurRank + 1;

  void execOps(
    Int32List v,
    int base,
    List<IrTagOp> ops,
    int atRank,
  ) {
    for (var i = 0; i < ops.length; i++) {
      final op = ops[i];
      switch (op.op) {
        case IrTagOpKind.setPos:
          v[base + op.dst] = atRank;
        case IrTagOpKind.setNeg:
          v[base + op.dst] = -1;
        case IrTagOpKind.copy:
          v[base + op.dst] = v[base + op.src!];
      }
    }
  }

  void recordAcceptF(Int32List v, int cmdId, int atRank) {
    if (cmdId != 0 && regCountF > 0) {
      execOps(v, 0, cmdsF[cmdId], atRank);
    }
    v[offMarkerF] = atRank;
  }

  void recordAcceptL(Int32List v, int cmdId, int atRank) {
    if (cmdId != 0 && regCountL > 0) {
      execOps(v, offRegsL, cmdsL[cmdId], atRank);
    }
    final candEnd = (meL != null && v[offRegsL + meL] >= 0)
        ? v[offRegsL + meL]
        : atRank;
    final prevMarker = v[offMarkerL];
    if (prevMarker < 0 || candEnd >= prevMarker) {
      v[offMarkerL] = candEnd;
      for (var ci = 0; ci < capCount; ci++) {
        final c = capsL[ci];
        final cs = v[offRegsL + c.startReg];
        final ce = v[offRegsL + c.endReg];
        if (cs >= 0 && ce >= 0) {
          v[offBestCapL + ci * 2] = cs;
          v[offBestCapL + ci * 2 + 1] = ce;
        } else {
          v[offBestCapL + ci * 2] = -1;
          v[offBestCapL + ci * 2 + 1] = -1;
        }
      }
    }
  }

  int resolveEndF(Int32List v, int sF) {
    final mF = v[offMarkerF];
    if (sF == nF) return mF;
    if (mF < 0) return -1;
    if (meF != null && v[meF] >= 0) return v[meF];
    return mF;
  }

  void freezeDeadF(Int32List v) {
    final finalEnd = resolveEndF(v, 0);
    if (finalEnd >= 0 && capCount > 0) {
      for (var ci = 0; ci < capCount; ci++) {
        final c = capsF[ci];
        final cs = v[c.startReg];
        final ce = v[c.endReg];
        if (cs >= 0 && ce >= 0) {
          v[offFrozenCapF + ci * 2] = cs;
          v[offFrozenCapF + ci * 2 + 1] = ce;
        } else {
          v[offFrozenCapF + ci * 2] = -1;
          v[offFrozenCapF + ci * 2 + 1] = -1;
        }
      }
    } else if (capSlots > 0) {
      v.fillRange(offFrozenCapF, offFrozenCapF + capSlots, -1);
    }
    v[offMarkerF] = finalEnd;
    if (regCountF > 0) {
      v.fillRange(0, regCountF, -1);
    }
  }

  bool matchesDiffer(Int32List v, int sF) {
    final endF = resolveEndF(v, sF);
    final endL = v[offMarkerL];
    if (endF != endL) return true;
    if (endF < 0 || capCount == 0) return false;

    for (var ci = 0; ci < capCount; ci++) {
      final int sCapF;
      final int eCapF;
      if (sF == nF) {
        sCapF = v[offFrozenCapF + ci * 2];
        eCapF = v[offFrozenCapF + ci * 2 + 1];
      } else {
        final c = capsF[ci];
        final rs = v[c.startReg];
        final re = v[c.endReg];
        if (rs >= 0 && re >= 0) {
          sCapF = rs;
          eCapF = re;
        } else {
          sCapF = -1;
          eCapF = -1;
        }
      }
      final sCapL = v[offBestCapL + ci * 2];
      final eCapL = v[offBestCapL + ci * 2 + 1];
      if (sCapF != sCapL || eCapF != eCapL) return true;
    }
    return false;
  }

  final distinctScratch = Int32List(vecLen);
  void compressRanks(Int32List v) {
    var count = 0;
    for (var i = 0; i < vecLen; i++) {
      final val = v[i];
      if (val < 0) continue;
      // Insertion sort into distinctScratch[0..count).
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
      if (val < 0) continue;
      // Binary search rank in distinctScratch[0..count).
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
          v[i] = mid;
          break;
        }
      }
    }
  }

  final visited = <_RankStateKey>{};
  final queue = <_RankStateKey>[];

  void enqueue(int sF, int sL, Int32List v) {
    compressRanks(v);
    final key = _RankStateKey(sF, sL, Int32List.fromList(v));
    if (visited.add(key)) {
      if (visited.length > maxStates) {
        throw ScannerCompileException(
          'Lookahead leftmost/longest lockstep product exceeded '
          'maxTdfaStates ($maxStates)',
        );
      }
      queue.add(key);
    }
  }

  final scratch = Int32List(vecLen);
  final startPairs = <(int, int)>[
    (optF.startStates.startOfInput, optL.startStates.startOfInput),
    (
      optF.startStates.afterLineTerminator,
      optL.startStates.afterLineTerminator,
    ),
    (optF.startStates.afterWord, optL.startStates.afterWord),
    (
      optF.startStates.afterUnicodeIgnoreCaseWord,
      optL.startStates.afterUnicodeIgnoreCaseWord,
    ),
    (optF.startStates.afterLeadSurrogate, optL.startStates.afterLeadSurrogate),
    (optF.startStates.afterNonWord, optL.startStates.afterNonWord),
  ];

  for (final (sF0, sL0) in startPairs) {
    scratch.fillRange(0, vecLen, -1);
    scratch[offCurRank] = 0;

    // Site 1: Start-state saveMarker check at pos == start (rank 0).
    if (statesF[sF0].saveMarker) {
      recordAcceptF(scratch, statesF[sF0].finalTagCmd, 0);
    }
    if (statesL[sL0].saveMarker) {
      recordAcceptL(scratch, statesL[sL0].finalTagCmd, 0);
    }
    enqueue(sF0, sL0, scratch);
  }

  var cursor = 0;
  while (cursor < queue.length) {
    final cur = queue[cursor++];
    final sF = cur.sF;
    final sL = cur.sL;
    final curRanks = cur.ranks;
    final curRank = curRanks[offCurRank];
    final stF = sF < nF ? statesF[sF] : null;
    final stL = sL < nL ? statesL[sL] : null;

    // Site 5: EOF check at current position.
    scratch.setAll(0, curRanks);
    if (stF != null && !stF.saveMarker && stF.eofAcceptRule != null) {
      recordAcceptF(scratch, stF.eofTagCmd, curRank);
    }
    if (stL != null && !stL.saveMarker && stL.eofAcceptRule != null) {
      recordAcceptL(scratch, stL.eofTagCmd, curRank);
    }
    if (matchesDiffer(scratch, sF)) {
      return true;
    }

    // Step across every non-EOF equivalence class 1..K-1.
    final nextRank = curRank + 1;
    for (var ec = 1; ec < k; ec++) {
      scratch.setAll(0, curRanks);
      final tF = stF?.transitionFor(ec);
      final tL = stL?.transitionFor(ec);

      // Site 2: Pre-step lookaheadAcceptRule at curRank.
      if (tF?.lookaheadAcceptRule != null) {
        recordAcceptF(scratch, tF!.lookaheadTagCmd, curRank);
      }
      if (tL?.lookaheadAcceptRule != null) {
        recordAcceptL(scratch, tL!.lookaheadTagCmd, curRank);
      }

      // Site 3: Dead-exit acceptRule vs consuming tagCmd at curRank.
      var sFNext = sF;
      if (stF != null) {
        final toF = tF?.to;
        if (toF == null) {
          if (!stF.saveMarker &&
              tF?.lookaheadAcceptRule == null &&
              stF.acceptRule != null) {
            recordAcceptF(scratch, stF.finalTagCmd, curRank);
          }
          freezeDeadF(scratch);
          sFNext = nF;
        } else {
          if (tF!.tagCmd != 0 && regCountF > 0) {
            execOps(scratch, 0, cmdsF[tF.tagCmd], curRank);
          }
          sFNext = toF;
        }
      }

      var sLNext = sL;
      if (stL != null) {
        final toL = tL?.to;
        if (toL == null) {
          if (!stL.saveMarker &&
              tL?.lookaheadAcceptRule == null &&
              stL.acceptRule != null) {
            recordAcceptL(scratch, stL.finalTagCmd, curRank);
          }
          if (regCountL > 0) {
            scratch.fillRange(offRegsL, offRegsL + regCountL, -1);
          }
          sLNext = nL;
        } else {
          if (tL!.tagCmd != 0 && regCountL > 0) {
            execOps(scratch, offRegsL, cmdsL[tL.tagCmd], curRank);
          }
          sLNext = toL;
        }
      }

      // Site 4: Entered target saveMarker at nextRank.
      if (sFNext < nF && statesF[sFNext].saveMarker) {
        recordAcceptF(scratch, statesF[sFNext].finalTagCmd, nextRank);
      }
      if (sLNext < nL && statesL[sLNext].saveMarker) {
        recordAcceptL(scratch, statesL[sLNext].finalTagCmd, nextRank);
      }

      if (sFNext == nF && sLNext == nL) {
        if (matchesDiffer(scratch, nF)) {
          return true;
        }
        continue;
      }

      scratch[offCurRank] = nextRank;
      enqueue(sFNext, sLNext, scratch);
    }
  }

  return false;
}

@immutable
final class _RankStateKey {
  _RankStateKey(this.sF, this.sL, this.ranks)
    : _hash = Object.hash(sF, sL, Object.hashAll(ranks));

  final int sF;
  final int sL;
  final Int32List ranks;
  final int _hash;

  @override
  bool operator ==(Object other) {
    if (identical(this, other)) return true;
    if (other is! _RankStateKey ||
        sF != other.sF ||
        sL != other.sL ||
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
