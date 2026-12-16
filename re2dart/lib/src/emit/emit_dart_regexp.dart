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

import 'package:meta/meta.dart';

import '../annotations.dart';
import '../dfa/charset.dart';
import '../dfa/determinize.dart';
import '../dfa/ir.dart';
import '../dfa/subset_check.dart';
import '../dfa/tnfa.dart';
import '../syntax/ast.dart';
import 'emit_dart_table.dart';

/// Compiled per-rule metadata passed to [emitDartRegExpFromRules].
@immutable
final class RegExpRuleInput {
  const RegExpRuleInput({
    required this.id,
    required this.name,
    required this.ast,
    required this.caseSensitive,
    required this.multiLine,
    required this.dotAll,
    required this.captureCount,
  });

  final int id;
  final String name;
  final RegexNode ast;
  final bool caseSensitive;
  final bool multiLine;
  final bool dotAll;
  final int captureCount;
}

/// Emits Dart source code in `ScannerMode.regexp` by partitioning [rules] into
/// minimal flag-compatible, conflict-free `dart:core` [RegExp] buckets.
String emitDartRegExpFromRules({
  required List<RegExpRuleInput> rules,
  required bool unicode,
  required MatchPolicy matchPolicy,
  ScannerBindingSpec? binding,
  String standaloneClassName = 'GeneratedScanner',
  IrMatch? midSurrogateMatch,
  bool hasPrecomputedMidSurrogate = false,
}) {
  if (rules.isEmpty) {
    throw const ScannerCompileException(
      'Scanner must define at least one rule.',
    );
  }
  if (binding != null) {
    validateScannerBindingSpec(
      ruleCount: rules.length,
      ruleCaptureCounts: <int>[for (final r in rules) r.captureCount],
      ruleNames: <String>[for (final r in rules) r.name],
      binding: binding,
    );
  } else if (standaloneClassName.isEmpty) {
    throw const ScannerCompileException(
      'standaloneClassName must not be empty.',
    );
  }

  // Stage 1: Resolve single-rule `leftmostFirst != longestMatch` conflicts.
  final entries = _expandRuleEntries(
    rules: rules,
    unicode: unicode,
    matchPolicy: matchPolicy,
    binding: binding,
  );

  // Stage 2 & 3: Partition entries into minimal acyclic `RegExp` buckets.
  final rawBuckets = matchPolicy == MatchPolicy.longestMatch
      ? _partitionLongestMatchBuckets(entries, unicode: unicode)
      : _partitionLeftmostFirstBuckets(entries);

  // Stage 4 & 5: Plan capture offsets and serialize each bucket's `RegExp`.
  final compiledBuckets = <_CompiledBucket>[
    for (var b = 0; b < rawBuckets.length; b++)
      _compileBucket(
        bucketIndex: b,
        raw: rawBuckets[b],
        rules: rules,
        unicode: unicode,
        binding: binding,
      ),
  ];

  // Stage 6: Emit Dart source code (`binding != null` vs standalone).
  if (binding != null) {
    return _emitBoundRegExpScanner(
      buckets: compiledBuckets,
      rules: rules,
      unicode: unicode,
      matchPolicy: matchPolicy,
      binding: binding,
    );
  }
  final resolvedMidSurrogate = unicode
      ? (hasPrecomputedMidSurrogate
            ? midSurrogateMatch
            : _computeMidSurrogateMatchFromRules(rules, matchPolicy))
      : null;
  return _emitStandaloneRegExpScanner(
    buckets: compiledBuckets,
    rules: rules,
    unicode: unicode,
    matchPolicy: matchPolicy,
    className: standaloneClassName,
    midSurrogateMatch: resolvedMidSurrogate,
  );
}

IrMatch? _computeMidSurrogateMatchFromRules(
  List<RegExpRuleInput> rules,
  MatchPolicy matchPolicy,
) {
  final loweredRules = <LoweredRule>[
    for (var i = 0; i < rules.length; i++)
      LoweredRule(
        id: i,
        name: rules[i].name,
        root: lowerRegexToUtf16(
          rules[i].ast,
          unicode: true,
          caseSensitive: rules[i].caseSensitive,
          dotAll: rules[i].dotAll,
        ),
      ),
  ];
  final alphabet = partitionAlphabet(
    <LoweredNode>[for (final r in loweredRules) r.root],
    unicode: true,
  );
  final tnfa = buildScannerTnfa(loweredRules, alphabet);
  final tdfa = determinizeTnfa(
    tnfa,
    unicode: true,
    matchPolicy: matchPolicy,
  );
  return interpretScannerIr(
    tdfa.toScannerIr(),
    '\uD83D\uDE00',
    1,
    stickySurrogateStepBack: false,
  );
}

// ---------------------------------------------------------------------------
// Stage 1: Single-Rule Branch Splitting & Decision #5 Lookahead Validation
// ---------------------------------------------------------------------------

final class _FlagTuple {
  const _FlagTuple({
    required this.caseSensitive,
    required this.multiLine,
    required this.dotAll,
  });

  final bool caseSensitive;
  final bool multiLine;
  final bool dotAll;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is _FlagTuple &&
          caseSensitive == other.caseSensitive &&
          multiLine == other.multiLine &&
          dotAll == other.dotAll;

  @override
  int get hashCode => Object.hash(caseSensitive, multiLine, dotAll);
}

final class _RuleEntry {
  const _RuleEntry({
    required this.globalPriority,
    required this.ruleId,
    required this.ruleName,
    required this.branchIndex,
    required this.ast,
    required this.flags,
  });

  final int globalPriority;
  final int ruleId;
  final String ruleName;
  final int branchIndex;
  final RegexNode ast;
  final _FlagTuple flags;
}

List<_RuleEntry> _expandRuleEntries({
  required List<RegExpRuleInput> rules,
  required bool unicode,
  required MatchPolicy matchPolicy,
  required ScannerBindingSpec? binding,
}) {
  final entries = <_RuleEntry>[];
  var nextPriority = 0;

  for (var i = 0; i < rules.length; i++) {
    final r = rules[i];
    final flags = _FlagTuple(
      caseSensitive: r.caseSensitive,
      multiLine: r.multiLine,
      dotAll: r.dotAll,
    );

    if (matchPolicy == MatchPolicy.leftmostFirst) {
      entries.add(
        _RuleEntry(
          globalPriority: nextPriority++,
          ruleId: r.id,
          ruleName: r.name,
          branchIndex: 0,
          ast: r.ast,
          flags: flags,
        ),
      );
      continue;
    }

    final hasConflict = hasLeftmostLongestConflict(
      r.ast,
      unicode: unicode,
      caseSensitive: r.caseSensitive,
      dotAll: r.dotAll,
    );
    if (!hasConflict) {
      entries.add(
        _RuleEntry(
          globalPriority: nextPriority++,
          ruleId: r.id,
          ruleName: r.name,
          branchIndex: 0,
          ast: r.ast,
          flags: flags,
        ),
      );
      continue;
    }

    final branches = _flattenSplittableBranches(r.ast);
    if (branches.length <= 1) {
      throw ScannerCompileException(
        'Rule "${r.name}" has an irreducible leftmostFirst vs longestMatch '
        'conflict (such as a reluctant quantifier or nested alternation) that '
        'cannot be compiled in ScannerMode.regexp; use ScannerMode.code or '
        'ScannerMode.table.',
        ruleName: r.name,
      );
    }

    for (final b in branches) {
      if (hasLeftmostLongestConflict(
        b,
        unicode: unicode,
        caseSensitive: r.caseSensitive,
        dotAll: r.dotAll,
      )) {
        throw ScannerCompileException(
          'Rule "${r.name}" contains a branch with an irreducible '
          'leftmostFirst vs longestMatch conflict in ScannerMode.regexp; '
          'use ScannerMode.code or ScannerMode.table.',
          ruleName: r.name,
        );
      }
    }

    // Decision #5 guard: if the rule uses consuming trailing lookahead and two
    // overlapping branches contain observed captures, `RegExp.matchAsPrefix`
    // discards lookahead consumption length and cannot replicate TDFA capture
    // overwrite semantics on tied effective match ends.
    final observedGroups = binding == null
        ? <int>{for (var g = 1; g <= r.captureCount; g++) g}
        : <int>{for (final p in binding.rules[i].params) p.captureGroup};

    if (observedGroups.isNotEmpty &&
        _hasConsumingLookahead(
          r.ast,
          unicode: unicode,
          caseSensitive: r.caseSensitive,
          dotAll: r.dotAll,
        )) {
      for (var p = 0; p < branches.length; p++) {
        for (var q = p + 1; q < branches.length; q++) {
          final pHasCap = _astContainsAnyCapture(branches[p], observedGroups);
          final qHasCap = _astContainsAnyCapture(branches[q], observedGroups);
          if ((pHasCap || qHasCap) &&
              rulesOverlap(
                branches[p],
                branches[q],
                unicode: unicode,
                caseSensitiveA: r.caseSensitive,
                dotAllA: r.dotAll,
                caseSensitiveB: r.caseSensitive,
                dotAllB: r.dotAll,
              )) {
            throw ScannerCompileException(
              'Rule "${r.name}" contains overlapping branches with consuming '
              'trailing lookahead and observed captures whose longestMatch '
              'semantics cannot be represented in ScannerMode.regexp; '
              'use ScannerMode.code or ScannerMode.table.',
              ruleName: r.name,
            );
          }
        }
      }
    }

    for (var bIdx = 0; bIdx < branches.length; bIdx++) {
      entries.add(
        _RuleEntry(
          globalPriority: nextPriority++,
          ruleId: r.id,
          ruleName: r.name,
          branchIndex: bIdx,
          ast: branches[bIdx],
          flags: flags,
        ),
      );
    }
  }

  return entries;
}

List<RegexNode> _flattenSplittableBranches(RegexNode node) {
  switch (node) {
    case AlternationNode(:final alternatives):
      return <RegexNode>[
        for (final alt in alternatives) ..._flattenSplittableBranches(alt),
      ];
    case CaptureNode(:final index, :final name, :final body):
      final inner = _flattenSplittableBranches(body);
      if (inner.length <= 1) return <RegexNode>[node];
      return <RegexNode>[
        for (final b in inner) CaptureNode(index: index, name: name, body: b),
      ];
    case SequenceNode(:final children):
      if (children.isEmpty) return <RegexNode>[node];
      if (children.length == 1) return _flattenSplittableBranches(children[0]);
      // Distribute if exactly one child splits into `<= 32` branches (e.g.
      // `^(a|ab)$` or `(?<x>a|ab)(?=c)`).
      var splitIdx = -1;
      List<RegexNode>? splitParts;
      for (var i = 0; i < children.length; i++) {
        final parts = _flattenSplittableBranches(children[i]);
        if (parts.length > 1) {
          if (splitIdx != -1 || parts.length > 32) {
            return <RegexNode>[node];
          }
          splitIdx = i;
          splitParts = parts;
        }
      }
      if (splitIdx == -1 || splitParts == null) {
        return <RegexNode>[node];
      }
      return <RegexNode>[
        for (final part in splitParts)
          SequenceNode(<RegexNode>[
            ...children.sublist(0, splitIdx),
            part,
            ...children.sublist(splitIdx + 1),
          ]),
      ];
    default:
      return <RegexNode>[node];
  }
}

bool _astContainsAnyCapture(RegexNode node, Set<int> targetGroups) {
  switch (node) {
    case EmptyNode():
    case LiteralNode():
    case CharClassNode():
    case DotNode():
    case AssertionNode():
      return false;
    case CaptureNode(:final index, :final body):
      return targetGroups.contains(index) ||
          _astContainsAnyCapture(body, targetGroups);
    case LookaheadNode(:final body):
    case QuantifierNode(:final body):
      return _astContainsAnyCapture(body, targetGroups);
    case SequenceNode(:final children):
      return children.any((c) => _astContainsAnyCapture(c, targetGroups));
    case AlternationNode(:final alternatives):
      return alternatives.any((a) => _astContainsAnyCapture(a, targetGroups));
  }
}

bool _hasConsumingLookahead(
  RegexNode ast, {
  required bool unicode,
  required bool caseSensitive,
  required bool dotAll,
}) {
  final lowered = lowerRegexToUtf16(
    ast,
    unicode: unicode,
    caseSensitive: caseSensitive,
    dotAll: dotAll,
  );
  return _loweredHasConsumingLookahead(lowered);
}

bool _loweredHasConsumingLookahead(LoweredNode node) {
  switch (node) {
    case LoweredEmpty():
    case LoweredNever():
    case LoweredUnitRange():
    case LoweredAssertion():
      return false;
    case LoweredCapture(:final body):
      return _loweredHasConsumingLookahead(body);
    case LoweredLookahead(:final body):
      return _loweredContainsUnit(body);
    case LoweredSequence(:final children):
      return children.any(_loweredHasConsumingLookahead);
    case LoweredAlternation(:final alternatives):
      return alternatives.any(_loweredHasConsumingLookahead);
    case LoweredQuantifier(:final body, :final max):
      return max != 0 && _loweredHasConsumingLookahead(body);
  }
}

bool _loweredContainsUnit(LoweredNode node) {
  switch (node) {
    case LoweredEmpty():
    case LoweredNever():
    case LoweredAssertion():
      return false;
    case LoweredUnitRange(:final ranges):
      return ranges.isNotEmpty;
    case LoweredCapture(:final body):
    case LoweredLookahead(:final body):
      return _loweredContainsUnit(body);
    case LoweredSequence(:final children):
      return children.any(_loweredContainsUnit);
    case LoweredAlternation(:final alternatives):
      return alternatives.any(_loweredContainsUnit);
    case LoweredQuantifier(:final body, :final max):
      return max != 0 && _loweredContainsUnit(body);
  }
}

// ---------------------------------------------------------------------------
// Stage 2 & 3: Flag Grouping & Induced-Subgraph Acyclic Bucket Partitioning
// ---------------------------------------------------------------------------

final class _RawBucket {
  const _RawBucket({
    required this.flags,
    required this.entries,
  });

  final _FlagTuple flags;
  final List<_RuleEntry> entries;
}

List<_RawBucket> _partitionLeftmostFirstBuckets(List<_RuleEntry> entries) {
  final buckets = <_RawBucket>[];
  var curFlags = entries[0].flags;
  var curList = <_RuleEntry>[entries[0]];
  for (var i = 1; i < entries.length; i++) {
    final e = entries[i];
    if (e.flags == curFlags) {
      curList.add(e);
    } else {
      buckets.add(_RawBucket(flags: curFlags, entries: curList));
      curFlags = e.flags;
      curList = <_RuleEntry>[e];
    }
  }
  buckets.add(_RawBucket(flags: curFlags, entries: curList));
  return buckets;
}

List<_RawBucket> _partitionLongestMatchBuckets(
  List<_RuleEntry> entries, {
  required bool unicode,
}) {
  final byFlags = <_FlagTuple, List<_RuleEntry>>{};
  for (final e in entries) {
    (byFlags[e.flags] ??= <_RuleEntry>[]).add(e);
  }

  final result = <_RawBucket>[];
  for (final mapEntry in byFlags.entries) {
    final flags = mapEntry.key;
    final group = mapEntry.value;
    final m = group.length;
    if (m == 1) {
      result.add(_RawBucket(flags: flags, entries: group));
      continue;
    }

    // Build directed precedence graph `adj`: edge `u -> v` means `u` MUST
    // precede `v` if placed in the same `RegExp` bucket.
    final adj = List<Set<int>>.generate(m, (_) => <int>{}, growable: false);
    final inDeg = List<int>.filled(m, 0);

    for (var p = 0; p < m; p++) {
      for (var q = p + 1; q < m; q++) {
        final ep = group[p];
        final eq = group[q];
        final overlap = rulesOverlap(
          ep.ast,
          eq.ast,
          unicode: unicode,
          caseSensitiveA: flags.caseSensitive,
          dotAllA: flags.dotAll,
          caseSensitiveB: flags.caseSensitive,
          dotAllB: flags.dotAll,
        );
        final pPrefixQ = ruleIsStrictPrefixOf(
          ep.ast,
          eq.ast,
          unicode: unicode,
          caseSensitivePrefix: flags.caseSensitive,
          dotAllPrefix: flags.dotAll,
          caseSensitiveLonger: flags.caseSensitive,
          dotAllLonger: flags.dotAll,
        );
        final qPrefixP = ruleIsStrictPrefixOf(
          eq.ast,
          ep.ast,
          unicode: unicode,
          caseSensitivePrefix: flags.caseSensitive,
          dotAllPrefix: flags.dotAll,
          caseSensitiveLonger: flags.caseSensitive,
          dotAllLonger: flags.dotAll,
        );

        if (overlap || qPrefixP) {
          if (adj[p].add(q)) inDeg[q]++;
        }
        if (pPrefixQ) {
          if (adj[q].add(p)) inDeg[p]++;
        }
      }
    }

    final mutualDeg = List<int>.filled(m, 0);
    for (var u = 0; u < m; u++) {
      for (final v in adj[u]) {
        if (adj[v].contains(u)) {
          mutualDeg[u]++;
        }
      }
    }

    final orderedVertices = <int>[for (var u = 0; u < m; u++) u]
      ..sort((a, b) {
        final mc = mutualDeg[b].compareTo(mutualDeg[a]);
        if (mc != 0) return mc;
        final dc = (inDeg[b] + adj[b].length).compareTo(
          inDeg[a] + adj[a].length,
        );
        if (dc != 0) return dc;
        return a.compareTo(b);
      });

    final bucketVertexLists = <List<int>>[];
    for (final u in orderedVertices) {
      var placed = false;
      for (final bucket in bucketVertexLists) {
        if (_canAddWithoutCycle(u, bucket, adj)) {
          bucket.add(u);
          placed = true;
          break;
        }
      }
      if (!placed) {
        bucketVertexLists.add(<int>[u]);
      }
    }

    for (final bucket in bucketVertexLists) {
      final topo = _topologicalSortBucket(bucket, adj);
      result.add(
        _RawBucket(
          flags: flags,
          entries: <_RuleEntry>[for (final idx in topo) group[idx]],
        ),
      );
    }
  }

  result.sort((a, b) {
    final minA = a.entries
        .map((e) => e.globalPriority)
        .reduce((x, y) => x < y ? x : y);
    final minB = b.entries
        .map((e) => e.globalPriority)
        .reduce((x, y) => x < y ? x : y);
    return minA.compareTo(minB);
  });
  return result;
}

bool _canAddWithoutCycle(int u, List<int> bucket, List<Set<int>> adj) {
  final inSet = <int>{};
  final outList = <int>[];
  final bucketSet = <int>{...bucket};

  for (final v in bucket) {
    final vToU = adj[v].contains(u);
    final uToV = adj[u].contains(v);
    if (vToU && uToV) {
      return false;
    }
    if (vToU) {
      inSet.add(v);
    }
    if (uToV) {
      outList.add(v);
    }
  }
  if (inSet.isEmpty || outList.isEmpty) {
    return true;
  }

  // Check if any vertex in `inSet` is reachable from `outList` inside `G[bucket]`.
  final visited = <int>{...outList};
  final queue = <int>[...outList];
  var head = 0;
  while (head < queue.length) {
    final cur = queue[head++];
    if (inSet.contains(cur)) {
      return false;
    }
    for (final nxt in adj[cur]) {
      if (bucketSet.contains(nxt) && visited.add(nxt)) {
        queue.add(nxt);
      }
    }
  }
  return true;
}

List<int> _topologicalSortBucket(List<int> bucket, List<Set<int>> adj) {
  if (bucket.length <= 1) {
    return List<int>.of(bucket);
  }
  final bucketSet = <int>{...bucket};
  final localInDeg = <int, int>{for (final v in bucket) v: 0};
  for (final u in bucket) {
    for (final v in adj[u]) {
      if (bucketSet.contains(v)) {
        localInDeg[v] = localInDeg[v]! + 1;
      }
    }
  }

  final ready = <int>[
    for (final v in bucket)
      if (localInDeg[v] == 0) v,
  ]..sort();

  final ordered = <int>[];
  while (ready.isNotEmpty) {
    final u = ready.removeAt(0);
    ordered.add(u);
    for (final v in adj[u]) {
      if (!bucketSet.contains(v)) continue;
      final nd = localInDeg[v]! - 1;
      localInDeg[v] = nd;
      if (nd == 0) {
        ready
          ..add(v)
          ..sort();
      }
    }
  }
  assert(
    ordered.length == bucket.length,
    'Induced bucket subgraph must be DAG',
  );
  return ordered;
}

// ---------------------------------------------------------------------------
// Stage 4 & 5: Capture Offset Planning & AST-Based RegExp Serialization
// ---------------------------------------------------------------------------

sealed class _CaptureOffsetPlan {
  const _CaptureOffsetPlan();
}

final class _NeverMatchesOffsetPlan extends _CaptureOffsetPlan {
  const _NeverMatchesOffsetPlan();
}

final class _FixedPrefixOffsetPlan extends _CaptureOffsetPlan {
  const _FixedPrefixOffsetPlan({
    required this.anchorIsEnd,
    required this.delta,
  });

  final bool anchorIsEnd;
  final int delta;
}

final class _FixedSuffixOffsetPlan extends _CaptureOffsetPlan {
  const _FixedSuffixOffsetPlan({required this.delta});

  final int delta;
}

final class _PrefixGroupsOffsetPlan extends _CaptureOffsetPlan {
  const _PrefixGroupsOffsetPlan({
    required this.anchorIsEnd,
    required this.constDelta,
    required this.measuredNodes,
  });

  final bool anchorIsEnd;
  final int constDelta;
  final List<RegexNode> measuredNodes;
}

final class _CompiledEntry {
  const _CompiledEntry({
    required this.entry,
    required this.markerGroup,
    required this.captureGroupMap,
    required this.offsetPlans,
    required this.wrappedNodeGroupMap,
  });

  final _RuleEntry entry;
  final int? markerGroup;
  final Map<int, int> captureGroupMap;
  final Map<int, _CaptureOffsetPlan> offsetPlans;
  final Map<RegexNode, int> wrappedNodeGroupMap;
}

final class _CompiledBucket {
  const _CompiledBucket({
    required this.index,
    required this.flags,
    required this.pattern,
    required this.entries,
  });

  final int index;
  final _FlagTuple flags;
  final String pattern;
  final List<_CompiledEntry> entries;
}

_CompiledBucket _compileBucket({
  required int bucketIndex,
  required _RawBucket raw,
  required List<RegExpRuleInput> rules,
  required bool unicode,
  required ScannerBindingSpec? binding,
}) {
  final flags = raw.flags;
  final fixedLenMemo = Map<RegexNode, int?>.identity();

  int? fixedLen(RegexNode node) {
    if (fixedLenMemo.containsKey(node)) {
      return fixedLenMemo[node];
    }
    final lowered = lowerRegexToUtf16(
      node,
      unicode: unicode,
      caseSensitive: flags.caseSensitive,
      dotAll: flags.dotAll,
    );
    return fixedLenMemo[node] = _fixedLoweredUtf16Length(lowered);
  }

  var nextBucketGroup = 0;
  final patternParts = <String>[];
  final compiledEntries = <_CompiledEntry>[];
  final entryCount = raw.entries.length;

  for (var eIdx = 0; eIdx < entryCount; eIdx++) {
    final entry = raw.entries[eIdx];
    final ruleId = entry.ruleId;

    final keptGroups = <int>{};
    final offsetRequiredGroups = <int>{};
    if (binding == null) {
      final maxG = rules[ruleId].captureCount;
      for (var g = 1; g <= maxG; g++) {
        keptGroups.add(g);
        offsetRequiredGroups.add(g);
      }
    } else {
      for (final param in binding.rules[ruleId].params) {
        keptGroups.add(param.captureGroup);
        if (param.dartType == CaptureDartType.fileSpan ||
            param.dartType == CaptureDartType.sourceSpan ||
            (param.dartType == CaptureDartType.intType &&
                param.needsOverflowCheck)) {
          offsetRequiredGroups.add(param.captureGroup);
        }
      }
    }

    // Plan offsets for all captures in `entry.ast` belonging to
    // `offsetRequiredGroups`.
    final offsetPlans = <int, _CaptureOffsetPlan>{};
    final nodesToWrapAsGroup = Set<RegexNode>.identity();

    void planOffsets(RegexNode root) {
      final path = <RegexNode>[];
      void walk(RegexNode cur) {
        path.add(cur);
        if (cur is CaptureNode && offsetRequiredGroups.contains(cur.index)) {
          final plan = _planSingleCaptureOffset(
            capture: cur,
            ancestorPath: List<RegexNode>.of(path),
            entry: entry,
            fixedLen: fixedLen,
            keptGroups: keptGroups,
            nodesToWrapAsGroup: nodesToWrapAsGroup,
          );
          offsetPlans[cur.index] = plan;
        }
        switch (cur) {
          case EmptyNode():
          case LiteralNode():
          case CharClassNode():
          case DotNode():
          case AssertionNode():
            break;
          case CaptureNode(:final body):
          case LookaheadNode(:final body):
          case QuantifierNode(:final body):
            walk(body);
          case SequenceNode(:final children):
            for (final c in children) {
              walk(c);
            }
          case AlternationNode(:final alternatives):
            for (final a in alternatives) {
              walk(a);
            }
        }
        path.removeLast();
      }

      walk(root);
    }

    planOffsets(entry.ast);

    final needMarker = entryCount > 1 && eIdx < entryCount - 1;
    final int? markerGroup;
    if (needMarker) {
      markerGroup = ++nextBucketGroup;
    } else {
      markerGroup = null;
    }

    final captureGroupMap = <int, int>{};
    final wrappedNodeGroupMap = Map<RegexNode, int>.identity();

    final serializedEntry = _serializeRegexAst(
      entry.ast,
      unicode: unicode,
      keptGroups: keptGroups,
      nodesToWrapAsGroup: nodesToWrapAsGroup,
      allocGroup: () => ++nextBucketGroup,
      captureGroupMap: captureGroupMap,
      wrappedNodeGroupMap: wrappedNodeGroupMap,
    );

    if (needMarker) {
      patternParts.add('($serializedEntry)');
    } else if (entryCount > 1 && entry.ast is AlternationNode) {
      patternParts.add('(?:$serializedEntry)');
    } else {
      patternParts.add(serializedEntry);
    }

    compiledEntries.add(
      _CompiledEntry(
        entry: entry,
        markerGroup: markerGroup,
        captureGroupMap: captureGroupMap,
        offsetPlans: offsetPlans,
        wrappedNodeGroupMap: wrappedNodeGroupMap,
      ),
    );
  }

  return _CompiledBucket(
    index: bucketIndex,
    flags: flags,
    pattern: patternParts.join('|'),
    entries: compiledEntries,
  );
}

_CaptureOffsetPlan _planSingleCaptureOffset({
  required CaptureNode capture,
  required List<RegexNode> ancestorPath,
  required _RuleEntry entry,
  required int? Function(RegexNode) fixedLen,
  required Set<int> keptGroups,
  required Set<RegexNode> nodesToWrapAsGroup,
}) {
  // 1. Check `max == 0` ancestor (`{0}` never matches).
  for (var i = 0; i < ancestorPath.length - 1; i++) {
    final anc = ancestorPath[i];
    if (anc is QuantifierNode && anc.max == 0) {
      return const _NeverMatchesOffsetPlan();
    }
  }

  // 2. Locate anchor root (`m.end` if inside `LookaheadNode`, else `m.start`).
  var anchorRootIdx = 0;
  var anchorIsEnd = false;
  for (var i = 0; i < ancestorPath.length - 1; i++) {
    if (ancestorPath[i] is LookaheadNode) {
      anchorIsEnd = true;
      anchorRootIdx = i + 1;
      break;
    }
  }

  // 3. Enforce loop-variable diagnostic on all enclosing `QuantifierNode`s
  //    between `anchorRootIdx` and `capture`.
  var hasMultiIterQuantifier = false;
  for (var i = anchorRootIdx; i < ancestorPath.length - 1; i++) {
    final anc = ancestorPath[i];
    if (anc is QuantifierNode) {
      if (anc.max == 1) {
        continue;
      }
      final bodyLen = fixedLen(anc.body);
      if (bodyLen == 0) {
        continue;
      }
      if (anc.min == anc.max && bodyLen != null) {
        if (anc.min > 1) {
          hasMultiIterQuantifier = true;
        }
        continue;
      }
      final capLabel = capture.name != null
          ? '(?<${capture.name}>...)'
          : 'group ${capture.index}';
      throw ScannerCompileException(
        'Cannot compute exact SourceSpan/FileSpan offsets in '
        'ScannerMode.regexp for capture $capLabel inside a variable-length '
        'quantifier loop (Dart RegExpMatch does not expose capture start/end '
        'indices). Bind as String or use ScannerMode.code / ScannerMode.table.',
        ruleName: entry.ruleName,
      );
    }
  }

  // 4. Strategy 1: Fixed prefix from anchor root (`0` synthetic groups).
  var fixedPrefixOk = true;
  var fixedPrefixSum = 0;
  for (var i = anchorRootIdx; i < ancestorPath.length - 1; i++) {
    final parent = ancestorPath[i];
    final child = ancestorPath[i + 1];
    if (parent is SequenceNode) {
      final idx = _identityIndexOf(parent.children, child);
      for (var k = 0; k < idx; k++) {
        final w = fixedLen(parent.children[k]);
        if (w == null) {
          fixedPrefixOk = false;
          break;
        }
        fixedPrefixSum += w;
      }
      if (!fixedPrefixOk) break;
    } else if (parent is QuantifierNode && parent.min > 1) {
      fixedPrefixSum += (parent.min - 1) * fixedLen(parent.body)!;
    }
  }
  if (fixedPrefixOk) {
    return _FixedPrefixOffsetPlan(
      anchorIsEnd: anchorIsEnd,
      delta: fixedPrefixSum,
    );
  }

  // 5. Strategy 2: Fixed suffix to `m.end` (`0` synthetic groups, when not
  //    inside `LookaheadNode`). Note: if an enclosing quantifier is `{n}` with
  //    `n > 1`, loop-guard above guaranteed `fixedLen(body) != null`, and ECMA
  //    captures record the final (`n`-th) iteration, so 0 iterations follow!
  if (!anchorIsEnd && !hasMultiIterQuantifier) {
    var fixedSuffixOk = true;
    var fixedSuffixSum = 0;
    for (var i = anchorRootIdx; i < ancestorPath.length - 1; i++) {
      final parent = ancestorPath[i];
      final child = ancestorPath[i + 1];
      if (parent is SequenceNode) {
        final idx = _identityIndexOf(parent.children, child);
        for (var k = idx + 1; k < parent.children.length; k++) {
          final w = fixedLen(parent.children[k]);
          if (w == null) {
            fixedSuffixOk = false;
            break;
          }
          fixedSuffixSum += w;
        }
        if (!fixedSuffixOk) break;
      }
    }
    if (fixedSuffixOk) {
      return _FixedSuffixOffsetPlan(delta: fixedSuffixSum);
    }
  }

  // 6. Strategy 3: Segmented non-overlapping ancestor prefix groups.
  var constDelta = 0;
  final measuredNodes = <RegexNode>[];
  for (var i = anchorRootIdx; i < ancestorPath.length - 1; i++) {
    final parent = ancestorPath[i];
    final child = ancestorPath[i + 1];
    if (parent is SequenceNode) {
      final idx = _identityIndexOf(parent.children, child);
      for (var k = 0; k < idx; k++) {
        final left = parent.children[k];
        final w = fixedLen(left);
        if (w != null) {
          constDelta += w;
        } else {
          measuredNodes.add(left);
          if (!(left is CaptureNode && keptGroups.contains(left.index))) {
            nodesToWrapAsGroup.add(left);
          }
        }
      }
    } else if (parent is QuantifierNode && parent.min > 1) {
      constDelta += (parent.min - 1) * fixedLen(parent.body)!;
    }
  }
  return _PrefixGroupsOffsetPlan(
    anchorIsEnd: anchorIsEnd,
    constDelta: constDelta,
    measuredNodes: measuredNodes,
  );
}

int _identityIndexOf(List<RegexNode> list, RegexNode target) {
  for (var i = 0; i < list.length; i++) {
    if (identical(list[i], target)) {
      return i;
    }
  }
  throw StateError('Child node not found by identity in SequenceNode');
}

int? _fixedLoweredUtf16Length(LoweredNode node) {
  switch (node) {
    case LoweredEmpty():
    case LoweredAssertion():
    case LoweredLookahead():
      return 0;
    case LoweredNever():
      return null;
    case LoweredUnitRange(:final ranges):
      return ranges.isEmpty ? null : 1;
    case LoweredCapture(:final body):
      return _fixedLoweredUtf16Length(body);
    case LoweredSequence(:final children):
      var sum = 0;
      for (final c in children) {
        final w = _fixedLoweredUtf16Length(c);
        if (w == null) return null;
        sum += w;
      }
      return sum;
    case LoweredAlternation(:final alternatives):
      int? common;
      for (final alt in alternatives) {
        if (alt is LoweredNever) continue;
        final w = _fixedLoweredUtf16Length(alt);
        if (w == null) return null;
        if (common == null) {
          common = w;
        } else if (common != w) {
          return null;
        }
      }
      return common;
    case LoweredQuantifier(:final body, :final min, :final max):
      if (max == 0) return 0;
      final bw = _fixedLoweredUtf16Length(body);
      if (bw == 0) return 0;
      if (min == max && bw != null) {
        return min * bw;
      }
      return null;
  }
}

String _serializeRegexAst(
  RegexNode node, {
  required bool unicode,
  required Set<int> keptGroups,
  required Set<RegexNode> nodesToWrapAsGroup,
  required int Function() allocGroup,
  required Map<int, int> captureGroupMap,
  required Map<RegexNode, int> wrappedNodeGroupMap,
}) {
  String emitNode(RegexNode cur) {
    final int? wrappedGroup;
    if (nodesToWrapAsGroup.contains(cur)) {
      wrappedGroup = allocGroup();
      wrappedNodeGroupMap[cur] = wrappedGroup;
    } else {
      wrappedGroup = null;
    }

    final String core;
    switch (cur) {
      case EmptyNode():
        core = '(?:)';
      case LiteralNode(:final codePoint):
        core = _escapeRegexLiteral(codePoint, unicode: unicode);
      case DotNode():
        core = '.';
      case AssertionNode(:final kind):
        core = switch (kind) {
          AssertionKind.startOfInput || AssertionKind.startOfLine => '^',
          AssertionKind.endOfInput || AssertionKind.endOfLine => r'$',
          AssertionKind.wordBoundary => r'\b',
          AssertionKind.nonWordBoundary => r'\B',
        };
      case CharClassNode(:final items, :final negated):
        core = _serializeCharClass(items, negated: negated, unicode: unicode);
      case SequenceNode(:final children):
        if (children.isEmpty) {
          core = '(?:)';
        } else {
          final buf = StringBuffer();
          for (final c in children) {
            // Note: if `c` is in `nodesToWrapAsGroup`, `emitNode(c)` wraps `c`
            // in `(...)`, which already isolates any inner `AlternationNode`!
            if (c is AlternationNode && !nodesToWrapAsGroup.contains(c)) {
              buf.write('(?:${emitNode(c)})');
            } else {
              buf.write(emitNode(c));
            }
          }
          core = buf.toString();
        }
      case AlternationNode(:final alternatives):
        core = alternatives.map(emitNode).join('|');
      case QuantifierNode(:final body, :final min, :final max, :final greedy):
        final isAtomicBody =
            body is LiteralNode ||
            body is DotNode ||
            body is CharClassNode ||
            nodesToWrapAsGroup.contains(body) ||
            (body is CaptureNode && keptGroups.contains(body.index));
        final bodyStr = emitNode(body);
        final wrappedBody = isAtomicBody ? bodyStr : '(?:$bodyStr)';
        final quantSuffix = switch ((min, max)) {
          (0, null) => '*',
          (1, null) => '+',
          (0, 1) => '?',
          (_, final int m) when min == m => '{$min}',
          (_, null) => '{$min,}',
          (_, final int m) => '{$min,$m}',
        };
        core = '$wrappedBody$quantSuffix${greedy ? '' : '?'}';
      case CaptureNode(:final index, :final body):
        if (keptGroups.contains(index)) {
          final g = allocGroup();
          captureGroupMap[index] = g;
          core = '(${emitNode(body)})';
        } else {
          final bodyStr = emitNode(body);
          core = body is AlternationNode ? '(?:$bodyStr)' : bodyStr;
        }
      case LookaheadNode(:final body):
        core = '(?=${emitNode(body)})';
    }

    if (wrappedGroup != null) {
      return '($core)';
    }
    return core;
  }

  return emitNode(node);
}

String _serializeCharClass(
  List<CharClassItem> items, {
  required bool negated,
  required bool unicode,
}) {
  if (!negated && items.length == 1) {
    final single = items[0];
    if (single is CharClassShorthand) {
      return _serializeShorthand(single.kind);
    }
    if (single is CharClassUnicodeProperty) {
      return _serializeUnicodeProperty(single);
    }
  }
  final buf = StringBuffer('[');
  if (negated) {
    buf.write('^');
  }
  for (final item in items) {
    switch (item) {
      case CharClassLiteral(:final codePoint):
        buf.write(_escapeCharClassCodePoint(codePoint, unicode: unicode));
      case CharClassRange(:final from, :final to):
        buf
          ..write(_escapeCharClassCodePoint(from, unicode: unicode))
          ..write('-')
          ..write(_escapeCharClassCodePoint(to, unicode: unicode));
      case CharClassShorthand(:final kind):
        buf.write(_serializeShorthand(kind));
      case CharClassUnicodeProperty():
        buf.write(_serializeUnicodeProperty(item));
    }
  }
  buf.write(']');
  return buf.toString();
}

String _serializeShorthand(ShorthandClass kind) => switch (kind) {
  ShorthandClass.digit => r'\d',
  ShorthandClass.nonDigit => r'\D',
  ShorthandClass.whitespace => r'\s',
  ShorthandClass.nonWhitespace => r'\S',
  ShorthandClass.word => r'\w',
  ShorthandClass.nonWord => r'\W',
};

String _serializeUnicodeProperty(CharClassUnicodeProperty prop) {
  final p = prop.negated ? r'\P' : r'\p';
  return prop.value == null
      ? '$p{${prop.name}}'
      : '$p{${prop.name}=${prop.value}}';
}

String _escapeRegexLiteral(int cp, {required bool unicode}) => switch (cp) {
  0x00 => r'\x00',
  0x09 => r'\t',
  0x0A => r'\n',
  0x0B => r'\v',
  0x0C => r'\f',
  0x0D => r'\r',
  0x24 => r'\$',
  0x28 => r'\(',
  0x29 => r'\)',
  0x2A => r'\*',
  0x2B => r'\+',
  0x2E => r'\.',
  0x3F => r'\?',
  0x5B => r'\[',
  0x5C => r'\\',
  0x5D => r'\]',
  0x5E => r'\^',
  0x7B => r'\{',
  0x7C => r'\|',
  0x7D => r'\}',
  >= 0x20 && <= 0x7E => String.fromCharCode(cp),
  <= 0xFF => '\\x${cp.toRadixString(16).padLeft(2, '0')}',
  _ =>
    unicode
        ? '\\u{${cp.toRadixString(16)}}'
        : '\\u${cp.toRadixString(16).padLeft(4, '0')}',
};

String _escapeCharClassCodePoint(int cp, {required bool unicode}) =>
    switch (cp) {
      0x00 => r'\x00',
      0x09 => r'\t',
      0x0A => r'\n',
      0x0B => r'\v',
      0x0C => r'\f',
      0x0D => r'\r',
      0x2D => r'\-',
      0x5B => r'\[',
      0x5C => r'\\',
      0x5D => r'\]',
      0x5E => r'\^',
      >= 0x20 && <= 0x7E => String.fromCharCode(cp),
      <= 0xFF => '\\x${cp.toRadixString(16).padLeft(2, '0')}',
      _ =>
        unicode
            ? '\\u{${cp.toRadixString(16)}}'
            : '\\u${cp.toRadixString(16).padLeft(4, '0')}',
    };

// ---------------------------------------------------------------------------
// Stage 6: Dart Code Generation (`binding != null` & Standalone)
// ---------------------------------------------------------------------------

void _emitRegExpBucketDecls(
  StringBuffer out,
  List<_CompiledBucket> buckets, {
  required bool unicode,
  required String pfx,
}) {
  for (final b in buckets) {
    final patLit = _formatDartPatternString(b.pattern, indent: 4);
    final flagArgs = <String>[
      if (!b.flags.caseSensitive) 'caseSensitive: false',
      if (b.flags.multiLine) 'multiLine: true',
      if (b.flags.dotAll) 'dotAll: true',
      if (unicode) 'unicode: true',
    ];
    final argsStr = <String>[patLit, ...flagArgs].join(', ');
    out.writeln(
      '  static final RegExp ${pfx}Bucket${b.index} = RegExp($argsStr);',
    );
  }
}

String _formatDartPatternString(
  String pattern, {
  required int indent,
  int maxLineLength = 76,
}) {
  if (pattern.isEmpty) {
    return "''";
  }
  final lines = <String>[];
  final cur = StringBuffer("'");
  final maxChunk = maxLineLength - indent;
  for (var i = 0; i < pattern.length; i++) {
    final u = pattern.codeUnitAt(i);
    final esc = switch (u) {
      0x08 => r'\b',
      0x09 => r'\t',
      0x0A => r'\n',
      0x0B => r'\v',
      0x0C => r'\f',
      0x0D => r'\r',
      0x24 => r'\$',
      0x27 => r'\x27',
      0x5C => r'\\',
      >= 0x20 && <= 0x7E => String.fromCharCode(u),
      <= 0xFF => '\\x${u.toRadixString(16).padLeft(2, '0')}',
      _ => '\\u${u.toRadixString(16).padLeft(4, '0')}',
    };
    if (cur.length > 1 && cur.length + esc.length + 1 > maxChunk) {
      cur.write("'");
      lines.add(cur.toString());
      cur
        ..clear()
        ..write("'");
    }
    cur.write(esc);
  }
  cur.write("'");
  lines.add(cur.toString());
  return lines.join('\n${' ' * indent}');
}

String _emitBoundRegExpScanner({
  required List<_CompiledBucket> buckets,
  required List<RegExpRuleInput> rules,
  required bool unicode,
  required MatchPolicy matchPolicy,
  required ScannerBindingSpec binding,
}) {
  final used = reservedScannerNames(binding);
  final pfx = freshPrivatePrefix(used);
  final out = StringBuffer();
  out.writeln(
    'final class ${binding.generatedClassName} extends ${binding.className} {',
  );
  emitBoundConstructorDecl(out, binding);
  out.writeln();
  _emitRegExpBucketDecls(out, buckets, unicode: unicode, pfx: pfx);
  out.writeln();

  final endVar = freshLocalName('end', used);
  final startVar = freshLocalName('start', used);

  out.writeln('  @override');
  out.writeln('  ${boundScanReturnType(binding)} scan() {');
  out.writeln('    final $endVar = source.length;');
  out.writeln('    while (position < $endVar) {');
  out.writeln('      final $startVar = position;');

  if (buckets.length == 1) {
    final b = buckets[0];
    final mVar = freshLocalName('m', used);
    out.writeln(
      '      final $mVar = ${pfx}Bucket0.matchAsPrefix(source, $startVar);',
    );
    out.writeln('      if ($mVar == null || $mVar.start != $startVar) {');
    emitUnmatchedSpanCall(
      out,
      unicode: unicode,
      srcExpr: 'source',
      startExpr: startVar,
      endExpr: endVar,
      usedLocals: used,
      indent: '        ',
    );
    out.writeln('      }');
    final endPosVar = freshLocalName('endPos', used);
    out.writeln('      final $endPosVar = $mVar.end;');
    out.writeln('      position = $endPosVar;');
    out.writeln('      setMatchRange($startVar, $endPosVar);');
    _emitBucketEntryDispatchBound(
      out,
      bucket: b,
      mVar: mVar,
      binding: binding,
      usedLocals: used,
      indent: '      ',
    );
  } else if (matchPolicy == MatchPolicy.leftmostFirst) {
    final bestMVar = freshLocalName('bestMatch', used);
    final bestBVar = freshLocalName('bestBucket', used);
    out.writeln(
      '      var $bestMVar = ${pfx}Bucket0.matchAsPrefix(source, $startVar);',
    );
    out.writeln('      var $bestBVar = 0;');
    out.writeln(
      '      if ($bestMVar != null && $bestMVar.start != $startVar) {',
    );
    out.writeln('        $bestMVar = null;');
    out.writeln('        $bestBVar = -1;');
    out.writeln('      }');
    for (final b in buckets.skip(1)) {
      final mVar = freshLocalName('m${b.index}', used);
      out.writeln('      if ($bestMVar == null) {');
      out.writeln(
        '        final $mVar = '
        '${pfx}Bucket${b.index}.matchAsPrefix(source, $startVar);',
      );
      out.writeln('        if ($mVar != null && $mVar.start == $startVar) {');
      out.writeln('          $bestMVar = $mVar;');
      out.writeln('          $bestBVar = ${b.index};');
      out.writeln('        }');
      out.writeln('      }');
    }
    out.writeln('      if ($bestMVar == null) {');
    emitUnmatchedSpanCall(
      out,
      unicode: unicode,
      srcExpr: 'source',
      startExpr: startVar,
      endExpr: endVar,
      usedLocals: used,
      indent: '        ',
    );
    out.writeln('      }');
    final endPosVar = freshLocalName('endPos', used);
    out.writeln('      final $endPosVar = $bestMVar.end;');
    out.writeln('      position = $endPosVar;');
    out.writeln('      setMatchRange($startVar, $endPosVar);');
    out.writeln('      switch ($bestBVar) {');
    for (var i = 0; i < buckets.length; i++) {
      final b = buckets[i];
      out.writeln(
        i == buckets.length - 1
            ? '        default:'
            : '        case ${b.index}:',
      );
      _emitBucketEntryDispatchBound(
        out,
        bucket: b,
        mVar: bestMVar,
        binding: binding,
        usedLocals: Set<String>.of(used),
        indent: '          ',
      );
    }
    out.writeln('      }');
  } else {
    // Multi-bucket `MatchPolicy.longestMatch`.
    // Infer `dart:core.Match?` via `var` from bucket 0 without writing the
    // identifier `Match` so user token classes named `Match` never collide!
    final m0Var = freshLocalName('m0', used);
    final bestMVar = freshLocalName('bestMatch', used);
    final needsEntryIdx = buckets.any((b) => b.entries.length > 1);
    final bestEndVar = freshLocalName('bestEnd', used);
    final bestPrioVar = freshLocalName('bestPrio', used);
    final bestBVar = freshLocalName('bestBucket', used);
    final bestEVar = needsEntryIdx ? freshLocalName('bestEntry', used) : null;
    out.writeln(
      '      final $m0Var = ${pfx}Bucket0.matchAsPrefix(source, $startVar);',
    );
    out.writeln(
      '      var $bestMVar = '
      '$m0Var != null && $m0Var.start == $startVar ? $m0Var : null;',
    );
    out.writeln('      var $bestEndVar = -1;');
    out.writeln('      var $bestPrioVar = 0x7FFFFFFF;');
    out.writeln('      var $bestBVar = -1;');
    if (bestEVar != null) {
      out.writeln('      var $bestEVar = -1;');
    }
    out.writeln('      if ($bestMVar != null) {');
    final (e0Expr, p0Expr, pre0Lines) = _emitWinningEntryLookup(
      bucket: buckets[0],
      mVar: bestMVar,
      usedLocals: Set<String>.of(used),
      indent: '        ',
    );
    for (final line in pre0Lines) {
      out.writeln(line);
    }
    out.writeln('        $bestEndVar = $bestMVar.end;');
    out.writeln('        $bestPrioVar = $p0Expr;');
    out.writeln('        $bestBVar = 0;');
    if (bestEVar != null) {
      out.writeln('        $bestEVar = $e0Expr;');
    }
    out.writeln('      }');

    for (final b in buckets.skip(1)) {
      final mVar = freshLocalName('m${b.index}', used);
      out.writeln(
        '      final $mVar = '
        '${pfx}Bucket${b.index}.matchAsPrefix(source, $startVar);',
      );
      out.writeln(
        '      if ($mVar != null && '
        '$mVar.start == $startVar && '
        '$mVar.end >= $bestEndVar) {',
      );
      final (eIdxExpr, prioExpr, preLines) = _emitWinningEntryLookup(
        bucket: b,
        mVar: mVar,
        usedLocals: Set<String>.of(used),
        indent: '        ',
      );
      for (final line in preLines) {
        out.writeln(line);
      }
      out.writeln(
        '        if ($mVar.end > $bestEndVar || $prioExpr < $bestPrioVar) {',
      );
      out.writeln('          $bestMVar = $mVar;');
      out.writeln('          $bestEndVar = $mVar.end;');
      out.writeln('          $bestPrioVar = $prioExpr;');
      out.writeln('          $bestBVar = ${b.index};');
      if (bestEVar != null) {
        out.writeln('          $bestEVar = $eIdxExpr;');
      }
      out.writeln('        }');
      out.writeln('      }');
    }

    out.writeln('      if ($bestMVar == null) {');
    emitUnmatchedSpanCall(
      out,
      unicode: unicode,
      srcExpr: 'source',
      startExpr: startVar,
      endExpr: endVar,
      usedLocals: used,
      indent: '        ',
    );
    out.writeln('      }');
    out.writeln('      position = $bestEndVar;');
    out.writeln('      setMatchRange($startVar, $bestEndVar);');
    out.writeln('      switch ($bestBVar) {');
    for (var i = 0; i < buckets.length; i++) {
      final b = buckets[i];
      out.writeln(
        i == buckets.length - 1
            ? '        default:'
            : '        case ${b.index}:',
      );
      _emitIndexedEntryDispatchBound(
        out,
        bucket: b,
        entryIdxVar: bestEVar ?? '',
        mVar: bestMVar,
        binding: binding,
        usedLocals: Set<String>.of(used),
        indent: '          ',
      );
    }
    out.writeln('      }');
  }

  out.writeln('    }');
  if (!binding.isVoidScanner) {
    out.writeln('    return null;');
  }
  out.writeln('  }');
  out.writeln('}');
  return out.toString();
}

void _emitBucketEntryDispatchBound(
  StringBuffer out, {
  required _CompiledBucket bucket,
  required String mVar,
  required ScannerBindingSpec binding,
  required Set<String> usedLocals,
  required String indent,
}) {
  if (bucket.entries.length == 1) {
    _emitSingleEntryActionBound(
      out,
      ce: bucket.entries[0],
      mVar: mVar,
      binding: binding,
      usedLocals: Set<String>.of(usedLocals),
      indent: indent,
    );
    return;
  }
  for (var i = 0; i < bucket.entries.length; i++) {
    final ce = bucket.entries[i];
    if (i == 0) {
      out.writeln('${indent}if ($mVar.group(${ce.markerGroup!}) != null) {');
    } else if (i < bucket.entries.length - 1) {
      out.writeln(
        '$indent} else if ($mVar.group(${ce.markerGroup!}) != null) {',
      );
    } else {
      out.writeln('$indent} else {');
    }
    _emitSingleEntryActionBound(
      out,
      ce: ce,
      mVar: mVar,
      binding: binding,
      usedLocals: Set<String>.of(usedLocals),
      indent: '$indent  ',
    );
  }
  out.writeln('$indent}');
}

void _emitIndexedEntryDispatchBound(
  StringBuffer out, {
  required _CompiledBucket bucket,
  required String entryIdxVar,
  required String mVar,
  required ScannerBindingSpec binding,
  required Set<String> usedLocals,
  required String indent,
}) {
  if (bucket.entries.length == 1) {
    _emitSingleEntryActionBound(
      out,
      ce: bucket.entries[0],
      mVar: mVar,
      binding: binding,
      usedLocals: Set<String>.of(usedLocals),
      indent: indent,
    );
    return;
  }
  out.writeln('${indent}switch ($entryIdxVar) {');
  for (var i = 0; i < bucket.entries.length; i++) {
    out.writeln(
      i == bucket.entries.length - 1
          ? '$indent  default:'
          : '$indent  case $i:',
    );
    _emitSingleEntryActionBound(
      out,
      ce: bucket.entries[i],
      mVar: mVar,
      binding: binding,
      usedLocals: Set<String>.of(usedLocals),
      indent: '$indent    ',
    );
  }
  out.writeln('$indent}');
}

void _emitSingleEntryActionBound(
  StringBuffer out, {
  required _CompiledEntry ce,
  required String mVar,
  required ScannerBindingSpec binding,
  required Set<String> usedLocals,
  required String indent,
}) {
  final ruleBind = binding.rules[ce.entry.ruleId];
  final argExprs = <String>[];

  for (var pIdx = 0; pIdx < ruleBind.params.length; pIdx++) {
    final param = ruleBind.params[pIdx];
    final bucketGroup = ce.captureGroupMap[param.captureGroup];
    final plan = ce.offsetPlans[param.captureGroup];

    if (bucketGroup == null || plan is _NeverMatchesOffsetPlan) {
      final expr = 'null';
      argExprs.add(param.isNamed ? '${param.paramName}: $expr' : expr);
      continue;
    }

    final needsOffsets =
        param.dartType == CaptureDartType.fileSpan ||
        param.dartType == CaptureDartType.sourceSpan ||
        (param.dartType == CaptureDartType.intType && param.needsOverflowCheck);

    if (!needsOffsets) {
      if (!param.isNullable) {
        final rawText = '$mVar.group($bucketGroup)!';
        final conv = _formatTextOnlyCaptureConv(param.dartType, rawText);
        argExprs.add(param.isNamed ? '${param.paramName}: $conv' : conv);
      } else if (param.dartType == CaptureDartType.string) {
        final expr = '$mVar.group($bucketGroup)';
        argExprs.add(param.isNamed ? '${param.paramName}: $expr' : expr);
      } else {
        final gVar = freshLocalName('g$pIdx', usedLocals);
        out.writeln('${indent}final $gVar = $mVar.group($bucketGroup);');
        final conv = _formatTextOnlyCaptureConv(param.dartType, gVar);
        final expr = '$gVar == null ? null : $conv';
        argExprs.add(param.isNamed ? '${param.paramName}: $expr' : expr);
      }
      continue;
    }

    // Offset-backed parameter (`FileSpan`, `SourceSpan`, or overflow-checked `int`).
    final gVar = freshLocalName('g$pIdx', usedLocals);
    final sVar = freshLocalName('cs$pIdx', usedLocals);
    final eVar = freshLocalName('ce$pIdx', usedLocals);

    if (!param.isNullable) {
      out.writeln('${indent}final $gVar = $mVar.group($bucketGroup)!;');
      final (sExpr, eExpr) = _formatOffsetExprs(
        plan: plan!,
        ce: ce,
        mVar: mVar,
        textVar: gVar,
      );
      out.writeln('${indent}final $sVar = $sExpr;');
      out.writeln('${indent}final $eVar = $eExpr;');
      final conv = param.dartType == CaptureDartType.intType
          ? 'parseIntCapture($gVar, $sVar, $eVar)'
          : 'file.span($sVar, $eVar)';
      argExprs.add(param.isNamed ? '${param.paramName}: $conv' : conv);
    } else {
      final valVar = freshLocalName('cv$pIdx', usedLocals);
      final typeName = param.dartType == CaptureDartType.intType
          ? 'int?'
          : null;
      out.writeln('${indent}final $gVar = $mVar.group($bucketGroup);');
      if (typeName != null) {
        out.writeln('$indent$typeName $valVar;');
        out.writeln('${indent}if ($gVar != null) {');
        final (sExpr, eExpr) = _formatOffsetExprs(
          plan: plan!,
          ce: ce,
          mVar: mVar,
          textVar: gVar,
        );
        out.writeln('$indent  final $sVar = $sExpr;');
        out.writeln('$indent  final $eVar = $eExpr;');
        out.writeln('$indent  $valVar = parseIntCapture($gVar, $sVar, $eVar);');
        out.writeln('$indent}');
        argExprs.add(param.isNamed ? '${param.paramName}: $valVar' : valVar);
      } else {
        // Avoid naming `FileSpan?`/`SourceSpan?` so user files never need
        // `import 'package:source_span/source_span.dart';`!
        final (sExpr, eExpr) = _formatOffsetExprs(
          plan: plan!,
          ce: ce,
          mVar: mVar,
          textVar: gVar,
        );
        out.writeln(
          '${indent}final $sVar = $gVar == null ? -1 : $sExpr;',
        );
        final expr =
            '$gVar == null ? null : file.span($sVar, $sVar + $gVar.length)';
        argExprs.add(param.isNamed ? '${param.paramName}: $expr' : expr);
      }
    }
  }

  emitRuleActionDispatch(
    out,
    rule: ruleBind,
    argExprs: argExprs,
    usedLocals: usedLocals,
    indent: indent,
    tokenType: binding.tokenType,
  );
}

String _formatTextOnlyCaptureConv(CaptureDartType dartType, String textExpr) =>
    switch (dartType) {
      CaptureDartType.string => textExpr,
      CaptureDartType.intType => 'int.parse($textExpr)',
      CaptureDartType.doubleType => 'double.parse($textExpr)',
      CaptureDartType.bigIntType => 'BigInt.parse($textExpr)',
      CaptureDartType.fileSpan ||
      CaptureDartType.sourceSpan => throw StateError('Offset required'),
    };

(String, String) _formatOffsetExprs({
  required _CaptureOffsetPlan plan,
  required _CompiledEntry ce,
  required String mVar,
  required String textVar,
}) {
  switch (plan) {
    case _NeverMatchesOffsetPlan():
      throw StateError('Unreachable _NeverMatchesOffsetPlan');
    case _FixedPrefixOffsetPlan(:final anchorIsEnd, :final delta):
      final base = anchorIsEnd ? '$mVar.end' : '$mVar.start';
      final sExpr = delta == 0 ? base : '$base + $delta';
      return (sExpr, '$sExpr + $textVar.length');
    case _FixedSuffixOffsetPlan(:final delta):
      final eExpr = delta == 0 ? '$mVar.end' : '$mVar.end - $delta';
      return ('$eExpr - $textVar.length', eExpr);
    case _PrefixGroupsOffsetPlan(
      :final anchorIsEnd,
      :final constDelta,
      :final measuredNodes,
    ):
      final terms = <String>[
        anchorIsEnd ? '$mVar.end' : '$mVar.start',
        if (constDelta > 0) '$constDelta',
      ];
      for (final node in measuredNodes) {
        final int groupIdx;
        if (node is CaptureNode && ce.captureGroupMap.containsKey(node.index)) {
          groupIdx = ce.captureGroupMap[node.index]!;
        } else {
          groupIdx = ce.wrappedNodeGroupMap[node]!;
        }
        terms.add('$mVar.group($groupIdx)!.length');
      }
      final sExpr = terms.join(' + ');
      return (sExpr, '$sExpr + $textVar.length');
  }
}

(String, String, List<String>) _emitWinningEntryLookup({
  required _CompiledBucket bucket,
  required String mVar,
  required Set<String> usedLocals,
  required String indent,
}) {
  if (bucket.entries.length == 1) {
    return ('0', '${bucket.entries[0].entry.globalPriority}', const <String>[]);
  }
  final eVar = freshLocalName('eIdx', usedLocals);
  final pVar = freshLocalName('ePrio', usedLocals);
  final lines = <String>[
    '${indent}final int $eVar;',
    '${indent}final int $pVar;',
  ];
  for (var i = 0; i < bucket.entries.length; i++) {
    final ce = bucket.entries[i];
    if (i == 0) {
      lines.add('${indent}if ($mVar.group(${ce.markerGroup!}) != null) {');
    } else if (i < bucket.entries.length - 1) {
      lines.add(
        '$indent} else if ($mVar.group(${ce.markerGroup!}) != null) {',
      );
    } else {
      lines.add('$indent} else {');
    }
    lines
      ..add('$indent  $eVar = $i;')
      ..add('$indent  $pVar = ${ce.entry.globalPriority};');
  }
  lines.add('$indent}');
  return (eVar, pVar, lines);
}

String _emitStandaloneRegExpScanner({
  required List<_CompiledBucket> buckets,
  required List<RegExpRuleInput> rules,
  required bool unicode,
  required MatchPolicy matchPolicy,
  required String className,
  required IrMatch? midSurrogateMatch,
}) {
  final pfx = freshPrivatePrefix(<String>{className});
  final out = StringBuffer();
  out.writeln('final class $className {');
  out.writeln('  $className();');
  out.writeln();
  _emitRegExpBucketDecls(out, buckets, unicode: unicode, pfx: pfx);
  out.writeln();
  out.writeln(
    '  ({int ruleId, int start, int end, List<(int, int)?> captures})?',
  );
  out.writeln('  matchAsPrefix(String source, [int start = 0]) {');
  out.writeln(
    "    RangeError.checkValueInInterval(start, 0, source.length, 'start');",
  );
  if (unicode) {
    out.writeln('    if (start > 0 &&');
    out.writeln('        start < source.length &&');
    out.writeln('        (source.codeUnitAt(start - 1) & 0xFC00) == 0xD800 &&');
    out.writeln('        (source.codeUnitAt(start) & 0xFC00) == 0xDC00) {');
    out.writeln(
      '      return ${pfx}MatchAt(source, start - 1) ?? '
      '${pfx}MatchAt(source, start);',
    );
    out.writeln('    }');
  }
  out.writeln('    return ${pfx}MatchAt(source, start);');
  out.writeln('  }');
  out.writeln();
  out.writeln(
    '  ({int ruleId, int start, int end, List<(int, int)?> captures})?',
  );
  out.writeln('  matchAt(String source, [int start = 0]) {');
  out.writeln(
    "    RangeError.checkValueInInterval(start, 0, source.length, 'start');",
  );
  out.writeln('    return ${pfx}MatchAt(source, start);');
  out.writeln('  }');
  out.writeln();
  out.writeln(
    '  static ({int ruleId, int start, int end, List<(int, int)?> captures})?',
  );
  out.writeln('  ${pfx}MatchAt(String source, int start) {');
  if (unicode) {
    out.writeln('    if (start > 0 &&');
    out.writeln('        start < source.length &&');
    out.writeln('        (source.codeUnitAt(start - 1) & 0xFC00) == 0xD800 &&');
    out.writeln('        (source.codeUnitAt(start) & 0xFC00) == 0xDC00) {');
    if (midSurrogateMatch == null) {
      out.writeln('      return null;');
    } else {
      assert(
        midSurrogateMatch.start == 1 && midSurrogateMatch.end == 1,
        'Mid-surrogate match under unicode: true must be zero-width',
      );
      out.writeln('      return (');
      out.writeln('        ruleId: ${midSurrogateMatch.ruleId},');
      out.writeln('        start: start,');
      out.writeln('        end: start,');
      if (midSurrogateMatch.captures.isEmpty) {
        out.writeln('        captures: const <(int, int)?>[],');
      } else {
        out.writeln('        captures: <(int, int)?>[');
        for (final cap in midSurrogateMatch.captures) {
          out.writeln(
            '          ${cap == null ? "null" : "(start, start)"},',
          );
        }
        out.writeln('        ],');
      }
      out.writeln('      );');
    }
    out.writeln('    }');
  }

  final used = <String>{'source', 'start'};
  if (buckets.length == 1) {
    final b = buckets[0];
    out.writeln('    final m = ${pfx}Bucket0.matchAsPrefix(source, start);');
    out.writeln('    if (m == null || m.start != start) {');
    out.writeln('      return null;');
    out.writeln('    }');
    _emitStandaloneBucketReturn(
      out,
      bucket: b,
      rules: rules,
      mVar: 'm',
      entryIdxVar: null,
      usedLocals: used,
      indent: '    ',
    );
  } else if (matchPolicy == MatchPolicy.leftmostFirst) {
    for (final b in buckets) {
      final mVar = 'm${b.index}';
      out.writeln(
        '    final $mVar = '
        '${pfx}Bucket${b.index}.matchAsPrefix(source, start);',
      );
      out.writeln('    if ($mVar != null && $mVar.start == start) {');
      _emitStandaloneBucketReturn(
        out,
        bucket: b,
        rules: rules,
        mVar: mVar,
        entryIdxVar: null,
        usedLocals: Set<String>.of(used),
        indent: '      ',
      );
      out.writeln('    }');
    }
    out.writeln('    return null;');
  } else {
    final needsEntryIdx = buckets.any((b) => b.entries.length > 1);
    out.writeln('    final m0 = ${pfx}Bucket0.matchAsPrefix(source, start);');
    out.writeln(
      '    var bestMatch = m0 != null && m0.start == start ? m0 : null;',
    );
    out.writeln('    var bestEnd = -1;');
    out.writeln('    var bestPrio = 0x7FFFFFFF;');
    out.writeln('    var bestBucket = -1;');
    if (needsEntryIdx) {
      out.writeln('    var bestEntry = -1;');
    }
    out.writeln('    if (bestMatch != null) {');
    final (e0Expr, p0Expr, pre0Lines) = _emitWinningEntryLookup(
      bucket: buckets[0],
      mVar: 'bestMatch',
      usedLocals: Set<String>.of(used),
      indent: '      ',
    );
    for (final line in pre0Lines) {
      out.writeln(line);
    }
    out.writeln('      bestEnd = bestMatch.end;');
    out.writeln('      bestPrio = $p0Expr;');
    out.writeln('      bestBucket = 0;');
    if (needsEntryIdx) {
      out.writeln('      bestEntry = $e0Expr;');
    }
    out.writeln('    }');
    for (final b in buckets.skip(1)) {
      final mVar = 'm${b.index}';
      out.writeln(
        '    final $mVar = '
        '${pfx}Bucket${b.index}.matchAsPrefix(source, start);',
      );
      out.writeln(
        '    if ($mVar != null && '
        '$mVar.start == start && '
        '$mVar.end >= bestEnd) {',
      );
      final (eIdxExpr, prioExpr, preLines) = _emitWinningEntryLookup(
        bucket: b,
        mVar: mVar,
        usedLocals: Set<String>.of(used),
        indent: '      ',
      );
      for (final line in preLines) {
        out.writeln(line);
      }
      out.writeln('      if ($mVar.end > bestEnd || $prioExpr < bestPrio) {');
      out.writeln('        bestMatch = $mVar;');
      out.writeln('        bestEnd = $mVar.end;');
      out.writeln('        bestPrio = $prioExpr;');
      out.writeln('        bestBucket = ${b.index};');
      if (needsEntryIdx) {
        out.writeln('        bestEntry = $eIdxExpr;');
      }
      out.writeln('      }');
      out.writeln('    }');
    }
    out.writeln('    if (bestMatch == null) {');
    out.writeln('      return null;');
    out.writeln('    }');
    out.writeln('    switch (bestBucket) {');
    for (var i = 0; i < buckets.length; i++) {
      final b = buckets[i];
      out.writeln(
        i == buckets.length - 1 ? '      default:' : '      case ${b.index}:',
      );
      _emitStandaloneBucketReturn(
        out,
        bucket: b,
        rules: rules,
        mVar: 'bestMatch',
        entryIdxVar: needsEntryIdx ? 'bestEntry' : null,
        usedLocals: Set<String>.of(used),
        indent: '        ',
      );
    }
    out.writeln('    }');
  }

  out.writeln('  }');
  out.writeln('}');
  return out.toString();
}

void _emitStandaloneBucketReturn(
  StringBuffer out, {
  required _CompiledBucket bucket,
  required List<RegExpRuleInput> rules,
  required String mVar,
  required String? entryIdxVar,
  required Set<String> usedLocals,
  required String indent,
}) {
  if (bucket.entries.length == 1) {
    _emitStandaloneSingleEntryReturn(
      out,
      ce: bucket.entries[0],
      rules: rules,
      mVar: mVar,
      usedLocals: Set<String>.of(usedLocals),
      indent: indent,
    );
    return;
  }
  if (entryIdxVar != null) {
    out.writeln('${indent}switch ($entryIdxVar) {');
    for (var i = 0; i < bucket.entries.length; i++) {
      out.writeln(
        i == bucket.entries.length - 1
            ? '$indent  default:'
            : '$indent  case $i:',
      );
      _emitStandaloneSingleEntryReturn(
        out,
        ce: bucket.entries[i],
        rules: rules,
        mVar: mVar,
        usedLocals: Set<String>.of(usedLocals),
        indent: '$indent    ',
      );
    }
    out.writeln('$indent}');
    return;
  }
  for (var i = 0; i < bucket.entries.length; i++) {
    final ce = bucket.entries[i];
    if (i == 0) {
      out.writeln('${indent}if ($mVar.group(${ce.markerGroup!}) != null) {');
    } else if (i < bucket.entries.length - 1) {
      out.writeln(
        '$indent} else if ($mVar.group(${ce.markerGroup!}) != null) {',
      );
    } else {
      out.writeln('$indent} else {');
    }
    _emitStandaloneSingleEntryReturn(
      out,
      ce: ce,
      rules: rules,
      mVar: mVar,
      usedLocals: Set<String>.of(usedLocals),
      indent: '$indent  ',
    );
  }
  out.writeln('$indent}');
}

void _emitStandaloneSingleEntryReturn(
  StringBuffer out, {
  required _CompiledEntry ce,
  required List<RegExpRuleInput> rules,
  required String mVar,
  required Set<String> usedLocals,
  required String indent,
}) {
  final ruleId = ce.entry.ruleId;
  final capCount = rules[ruleId].captureCount;
  if (capCount == 0) {
    out.writeln('${indent}return (');
    out.writeln('$indent  ruleId: $ruleId,');
    out.writeln('$indent  start: start,');
    out.writeln('$indent  end: $mVar.end,');
    out.writeln('$indent  captures: const <(int, int)?>[],');
    out.writeln('$indent);');
    return;
  }

  final itemExprs = <String>[];
  for (var g = 1; g <= capCount; g++) {
    final bucketGroup = ce.captureGroupMap[g];
    final plan = ce.offsetPlans[g];
    if (bucketGroup == null || plan is _NeverMatchesOffsetPlan) {
      itemExprs.add('null');
      continue;
    }
    final gVar = freshLocalName('g$g', usedLocals);
    final sVar = freshLocalName('cs$g', usedLocals);
    out.writeln('${indent}final $gVar = $mVar.group($bucketGroup);');
    final (sExpr, _) = _formatOffsetExprs(
      plan: plan!,
      ce: ce,
      mVar: mVar,
      textVar: gVar,
    );
    out.writeln('${indent}final $sVar = $gVar == null ? -1 : $sExpr;');
    itemExprs.add('$gVar == null ? null : ($sVar, $sVar + $gVar.length)');
  }

  out.writeln('${indent}return (');
  out.writeln('$indent  ruleId: $ruleId,');
  out.writeln('$indent  start: start,');
  out.writeln('$indent  end: $mVar.end,');
  out.writeln('$indent  captures: <(int, int)?>[');
  for (final expr in itemExprs) {
    out.writeln('$indent    $expr,');
  }
  out.writeln('$indent  ],');
  out.writeln('$indent);');
}
