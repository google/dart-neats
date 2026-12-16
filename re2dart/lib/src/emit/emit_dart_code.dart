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
import 'emit_dart_table.dart';

const int _maxTunnelDepth = 16;
const int _maxKleeneRangeTerms = 8;
const int _maxRelationalSwitchIntervals = 64;
const int _maxDirectStateFunctionDepth = 32;

/// Emits Dart direct control-flow source code for [ir] (`ScannerMode.code`).
///
/// Supports all four [CodeStrategy] backends:
/// * [CodeStrategy.loopSwitch] — Dart 3 relational `switch (c)` with
///   complement `default:` folding, Kleene self-loops, hoisted bounds checks,
///   and forest-proven `inDegree == 1` state tunneling.
/// * [CodeStrategy.nestedIfs] — ASCII-weighted binary search tree over
///   contiguous UTF-16 code-unit spans.
/// * [CodeStrategy.classSwitch] — 128-entry ASCII lookup + conditional 2-stage
///   BMP page table (`_unicodeEc`) + dense `switch (ec)`.
/// * [CodeStrategy.stateFunctions] — Iterative Tarjan SCC decomposition into
///   private methods (`@pragma('vm:prefer-inline')` on small acyclic states)
///   with stack-safe trampoline fallback on deep DAGs.
String emitDartCode(
  ScannerIr ir, {
  CodeStrategy strategy = CodeStrategy.loopSwitch,
  ScannerBindingSpec? binding,
  String standaloneClassName = 'GeneratedScanner',
}) {
  ir.validate();
  if (binding != null) {
    validateScannerBindingSpec(
      ruleCount: ir.rules.length,
      ruleCaptureCounts: <int>[for (final r in ir.rules) r.captures.length],
      ruleNames: <String>[for (final r in ir.rules) r.name],
      binding: binding,
    );
  } else if (standaloneClassName.isEmpty) {
    throw const ScannerCompileException(
      'standaloneClassName must not be empty.',
    );
  }

  if (strategy == CodeStrategy.classSwitch &&
      ir.alphabet.classCount - 1 > ScannerTable.maxTableValue) {
    throw ScannerCompileException(
      'Alphabet max equivalence class (${ir.alphabet.classCount - 1}) exceeds '
      '16-bit table limit (${ScannerTable.maxTableValue}) in '
      'CodeStrategy.classSwitch.',
    );
  }

  final analysis = _CodeIrAnalysis.compute(ir, binding);
  final emitter = _DartCodeEmitter(
    ir: ir,
    strategy: strategy,
    binding: binding,
    standaloneClassName: standaloneClassName,
    analysis: analysis,
  );
  return emitter.emit();
}

// ---------------------------------------------------------------------------
// Pre-Emission Reachability, Register Liveness & Coalesced Transition Analysis
// ---------------------------------------------------------------------------

final class _CoalescedEdge {
  const _CoalescedEdge({
    required this.to,
    required this.effTagCmd,
    required this.lookaheadAcceptRule,
    required this.effLookaheadTagCmd,
    required this.classIds,
    required this.ranges,
  });

  final int? to;
  final int effTagCmd;
  final int? lookaheadAcceptRule;
  final int effLookaheadTagCmd;
  final List<int> classIds;

  /// Sorted, non-adjacent inclusive `[lo, hi]` UTF-16 code-unit intervals.
  final List<(int, int)> ranges;
}

final class _CharSpan {
  const _CharSpan(this.lo, this.hi, this.edge);

  final int lo;
  final int hi;
  final _CoalescedEdge? edge;

  int get weight {
    final asciiHi = math.min(hi, 0x7F);
    final asciiCount = lo <= asciiHi ? (asciiHi - lo + 1) : 0;
    final total = hi - lo + 1;
    return asciiCount * 10000 + (total - asciiCount);
  }
}

final class _CodeIrAnalysis {
  _CodeIrAnalysis._({
    required this.sSoi,
    required this.sLt,
    required this.sWord,
    required this.effUnicodeIcWord,
    required this.effLead,
    required this.sOther,
    required this.distinctStarts,
    required this.reachableIds,
    required this.isReachable,
    required this.hasAnyReachableAccept,
    required this.useEffectiveEnd,
    required this.needsMarkerVar,
    required this.neededBestRegs,
    required this.neededWorkRegs,
    required this.filteredCmdOps,
    required this.effCmdRemap,
    required this.edgesByState,
    required this.anyStateReadsChar,
  });

  final int sSoi;
  final int sLt;
  final int sWord;
  final int effUnicodeIcWord;
  final int effLead;
  final int sOther;
  final Set<int> distinctStarts;
  final List<int> reachableIds;
  final List<bool> isReachable;
  final bool hasAnyReachableAccept;
  final bool useEffectiveEnd;
  final bool needsMarkerVar;
  final List<int> neededBestRegs;
  final List<int> neededWorkRegs;
  final List<List<IrTagOp>> filteredCmdOps;
  final Int32List effCmdRemap;
  final List<List<_CoalescedEdge>> edgesByState;
  final bool anyStateReadsChar;

  int effCmd(int rawCmdId) => rawCmdId == 0 ? 0 : effCmdRemap[rawCmdId];

  static _CodeIrAnalysis compute(ScannerIr ir, ScannerBindingSpec? binding) {
    final starts = ir.startStates;
    final sSoi = starts.startOfInput;
    final sLt = starts.afterLineTerminator;
    final sWord = starts.afterWord;
    final sOther = starts.afterNonWord;
    final effUnicodeIcWord = ir.unicode && ir.unicodeIgnoreCaseWordBoundary
        ? starts.afterUnicodeIgnoreCaseWord
        : sOther;
    final effLead = ir.unicode ? starts.afterLeadSurrogate : sOther;
    final distinctStarts = <int>{
      sSoi,
      sLt,
      sWord,
      effUnicodeIcWord,
      effLead,
      sOther,
    };

    // 1. Reachable states BFS from effective start states.
    final stateCount = ir.states.length;
    final isReachable = List<bool>.filled(stateCount, false);
    final queue = <int>[];
    for (final s in distinctStarts) {
      if (!isReachable[s]) {
        isReachable[s] = true;
        queue.add(s);
      }
    }
    var head = 0;
    while (head < queue.length) {
      final sId = queue[head++];
      for (final tr in ir.states[sId].transitions) {
        final to = tr.to;
        if (to != null && !isReachable[to]) {
          isReachable[to] = true;
          queue.add(to);
        }
      }
    }
    final reachableIds = <int>[
      for (var i = 0; i < stateCount; i++)
        if (isReachable[i]) i,
    ];

    // 2. Reachable acceptance & lookahead analysis.
    var hasAnyReachableAccept = false;
    var hasReachableLiveLookahead = false;
    if (ir.rules.isNotEmpty) {
      for (final sId in reachableIds) {
        final s = ir.states[sId];
        if (s.acceptRule != null || s.eofAcceptRule != null) {
          hasAnyReachableAccept = true;
        }
        for (final tr in s.transitions) {
          if (tr.lookaheadAcceptRule != null) {
            hasAnyReachableAccept = true;
            if (tr.to != null) {
              hasReachableLiveLookahead = true;
            }
          }
        }
      }
    }

    // Decision #5: effective-end tracking whenever longestMatch and ANY rule
    // (including 1-rule scanners!) has `matchEndReg != null`.
    final useEffectiveEnd =
        ir.matchPolicy == MatchPolicy.longestMatch &&
        ir.rules.any((r) => r.matchEndReg != null);
    final needsMarkerVar =
        useEffectiveEnd || ir.needsMarker || hasReachableLiveLookahead;

    // 3. Exact register pruning (`neededBestRegs`, `neededWorkRegs`).
    final observedCapRegs = <int>{};
    if (binding == null) {
      for (final r in ir.rules) {
        for (final cap in r.captures) {
          observedCapRegs
            ..add(cap.startReg)
            ..add(cap.endReg);
        }
      }
    } else {
      for (var i = 0; i < binding.rules.length; i++) {
        final ruleBind = binding.rules[i];
        final irRule = ir.rules[i];
        for (final param in ruleBind.params) {
          final cap = irRule.captures.firstWhere(
            (c) => c.group == param.captureGroup,
          );
          observedCapRegs
            ..add(cap.startReg)
            ..add(cap.endReg);
        }
      }
    }

    final bestRegSet = useEffectiveEnd ? Set<int>.of(observedCapRegs) : <int>{};
    final workRegSet = <int>{
      ...observedCapRegs,
      for (final r in ir.rules)
        if (r.matchEndReg != null) r.matchEndReg!,
    };

    // Collect tag commands reachable from reachable states/transitions.
    final reachableCmds = <int>{};
    for (final sId in reachableIds) {
      final s = ir.states[sId];
      if (s.finalTagCmd != 0) reachableCmds.add(s.finalTagCmd);
      if (s.eofTagCmd != 0) reachableCmds.add(s.eofTagCmd);
      for (final tr in s.transitions) {
        if (tr.tagCmd != 0) reachableCmds.add(tr.tagCmd);
        if (tr.lookaheadTagCmd != 0) reachableCmds.add(tr.lookaheadTagCmd);
      }
    }

    // Close `workRegSet` backward under `IrTagOpKind.copy`.
    var changed = true;
    while (changed) {
      changed = false;
      for (final cmdId in reachableCmds) {
        final ops = ir.tagCommands[cmdId];
        for (var i = ops.length - 1; i >= 0; i--) {
          final op = ops[i];
          if (op.op == IrTagOpKind.copy &&
              workRegSet.contains(op.dst) &&
              workRegSet.add(op.src!)) {
            changed = true;
          }
        }
      }
    }

    final neededBestRegs = bestRegSet.toList()..sort();
    final neededWorkRegs = workRegSet.toList()..sort();

    // 4. Filter tag commands to `neededWorkRegs` and deduplicate identical
    //    effective command op lists so transitions coalesce maximally.
    final filteredCmdOps = <List<IrTagOp>>[const <IrTagOp>[]];
    final cmdKeyToEffId = <String, int>{'': 0};
    final effCmdRemap = Int32List(ir.tagCommands.length);
    for (var cmdId = 1; cmdId < ir.tagCommands.length; cmdId++) {
      final kept = <IrTagOp>[
        for (final op in ir.tagCommands[cmdId])
          if (workRegSet.contains(op.dst) &&
              !(op.op == IrTagOpKind.copy && op.dst == op.src))
            op,
      ];
      if (kept.isEmpty) {
        effCmdRemap[cmdId] = 0;
        continue;
      }
      final key = kept
          .map((o) => '${o.op.index}:${o.dst}:${o.src ?? -1}')
          .join(',');
      final effId = cmdKeyToEffId.putIfAbsent(key, () {
        final id = filteredCmdOps.length;
        filteredCmdOps.add(kept);
        return id;
      });
      effCmdRemap[cmdId] = effId;
    }

    // 5. Pre-group alphabet ranges by classId and coalesce per-state edges.
    final rangesByClass = List<List<(int, int)>>.generate(
      ir.alphabet.classCount,
      (_) => <(int, int)>[],
      growable: false,
    );
    for (final r in ir.alphabet.ranges) {
      rangesByClass[r.classId].add((r.start, r.end - 1));
    }

    final edgesByState = List<List<_CoalescedEdge>>.generate(
      stateCount,
      (_) => const <_CoalescedEdge>[],
      growable: false,
    );
    var anyStateReadsChar = false;

    for (final sId in reachableIds) {
      final s = ir.states[sId];
      if (s.transitions.isEmpty) {
        continue;
      }
      final groupedClasses = <(int?, int, int?, int), List<int>>{};
      for (final tr in s.transitions) {
        final effTag = effCmdRemap[tr.tagCmd];
        final effLaTag = effCmdRemap[tr.lookaheadTagCmd];
        // Pure dead transition (`to == null && lookaheadAcceptRule == null`) is
        // implicit; omit from non-dead coalesced edges.
        if (tr.to == null && tr.lookaheadAcceptRule == null) {
          continue;
        }
        final key = (tr.to, effTag, tr.lookaheadAcceptRule, effLaTag);
        (groupedClasses[key] ??= <int>[]).add(tr.classId);
      }
      if (groupedClasses.isEmpty) {
        continue;
      }
      anyStateReadsChar = true;
      final edges = <_CoalescedEdge>[];
      for (final entry in groupedClasses.entries) {
        final (to, effTag, laRule, effLaTag) = entry.key;
        final cIds = entry.value..sort();
        final rawIntervals = <(int, int)>[
          for (final cId in cIds) ...rangesByClass[cId],
        ]..sort((a, b) => a.$1.compareTo(b.$1));
        final merged = _mergeInclusiveIntervals(rawIntervals);
        edges.add(
          _CoalescedEdge(
            to: to,
            effTagCmd: effTag,
            lookaheadAcceptRule: laRule,
            effLookaheadTagCmd: effLaTag,
            classIds: cIds,
            ranges: merged,
          ),
        );
      }
      edgesByState[sId] = edges;
    }

    return _CodeIrAnalysis._(
      sSoi: sSoi,
      sLt: sLt,
      sWord: sWord,
      effUnicodeIcWord: effUnicodeIcWord,
      effLead: effLead,
      sOther: sOther,
      distinctStarts: distinctStarts,
      reachableIds: reachableIds,
      isReachable: isReachable,
      hasAnyReachableAccept: hasAnyReachableAccept,
      useEffectiveEnd: useEffectiveEnd,
      needsMarkerVar: needsMarkerVar,
      neededBestRegs: neededBestRegs,
      neededWorkRegs: neededWorkRegs,
      filteredCmdOps: filteredCmdOps,
      effCmdRemap: effCmdRemap,
      edgesByState: edgesByState,
      anyStateReadsChar: anyStateReadsChar,
    );
  }
}

List<(int, int)> _mergeInclusiveIntervals(List<(int, int)> sorted) {
  if (sorted.isEmpty) {
    return const <(int, int)>[];
  }
  final out = <(int, int)>[];
  var curLo = sorted[0].$1;
  var curHi = sorted[0].$2;
  for (var i = 1; i < sorted.length; i++) {
    final (lo, hi) = sorted[i];
    if (lo <= curHi + 1) {
      if (hi > curHi) curHi = hi;
    } else {
      out.add((curLo, curHi));
      curLo = lo;
      curHi = hi;
    }
  }
  out.add((curLo, curHi));
  return out;
}

List<(int, int)> _complementInclusive16(List<(int, int)> sorted) {
  final out = <(int, int)>[];
  var cursor = 0;
  for (final (lo, hi) in sorted) {
    if (lo > cursor) {
      out.add((cursor, lo - 1));
    }
    cursor = hi + 1;
  }
  if (cursor <= 0xFFFF) {
    out.add((cursor, 0xFFFF));
  }
  return out;
}

// ---------------------------------------------------------------------------
// Iterative Tarjan SCC Decomposition for `CodeStrategy.stateFunctions`
// ---------------------------------------------------------------------------

final class _SccDecomposition {
  _SccDecomposition._({
    required this.sccOfState,
    required this.sccs,
    required this.isCyclicScc,
    required this.dagHeight,
    required this.maxDagDepth,
  });

  final Int32List sccOfState;
  final List<List<int>> sccs;
  final List<bool> isCyclicScc;
  final Int32List dagHeight;
  final int maxDagDepth;

  static _SccDecomposition compute(
    ScannerIr ir,
    _CodeIrAnalysis analysis,
  ) {
    final stateCount = ir.states.length;
    final index = Int32List(stateCount)..fillRange(0, stateCount, -1);
    final lowlink = Int32List(stateCount);
    final onStack = Uint8List(stateCount);
    final tarjanStack = <int>[];
    final sccs = <List<int>>[];
    final sccOfState = Int32List(stateCount)..fillRange(0, stateCount, -1);
    var nextIndex = 0;

    // Iterative Tarjan DFS frame: (stateId, edgeIdx).
    final callStates = <int>[];
    final callEdgeIdx = <int>[];

    for (final root in analysis.reachableIds) {
      if (index[root] != -1) continue;
      index[root] = lowlink[root] = nextIndex++;
      onStack[root] = 1;
      tarjanStack.add(root);
      callStates.add(root);
      callEdgeIdx.add(0);

      while (callStates.isNotEmpty) {
        final v = callStates.last;
        final edges = analysis.edgesByState[v];
        final eIdx = callEdgeIdx.last;
        if (eIdx < edges.length) {
          callEdgeIdx[callEdgeIdx.length - 1] = eIdx + 1;
          final w = edges[eIdx].to;
          if (w == null) continue;
          if (index[w] == -1) {
            index[w] = lowlink[w] = nextIndex++;
            onStack[w] = 1;
            tarjanStack.add(w);
            callStates.add(w);
            callEdgeIdx.add(0);
          } else if (onStack[w] != 0) {
            if (index[w] < lowlink[v]) {
              lowlink[v] = index[w];
            }
          }
        } else {
          callStates.removeLast();
          callEdgeIdx.removeLast();
          if (callStates.isNotEmpty) {
            final parent = callStates.last;
            if (lowlink[v] < lowlink[parent]) {
              lowlink[parent] = lowlink[v];
            }
          }
          if (lowlink[v] == index[v]) {
            final sccId = sccs.length;
            final members = <int>[];
            while (true) {
              final w = tarjanStack.removeLast();
              onStack[w] = 0;
              sccOfState[w] = sccId;
              members.add(w);
              if (w == v) break;
            }
            members.sort();
            sccs.add(members);
          }
        }
      }
    }

    // Reverse topological order from Tarjan: `sccId == 0` is a sink SCC!
    final sccCount = sccs.length;
    final isCyclicScc = List<bool>.filled(sccCount, false);
    final dagHeight = Int32List(sccCount);
    var maxDagDepth = 0;

    for (var sccId = 0; sccId < sccCount; sccId++) {
      final members = sccs[sccId];
      var cyclic = members.length > 1;
      var height = 0;
      for (final u in members) {
        for (final e in analysis.edgesByState[u]) {
          final w = e.to;
          if (w == null) continue;
          final targetScc = sccOfState[w];
          if (targetScc == sccId) {
            cyclic = true;
          } else {
            final cand = dagHeight[targetScc] + 1;
            if (cand > height) {
              height = cand;
            }
          }
        }
      }
      isCyclicScc[sccId] = cyclic;
      dagHeight[sccId] = height;
      if (height > maxDagDepth) {
        maxDagDepth = height;
      }
    }

    return _SccDecomposition._(
      sccOfState: sccOfState,
      sccs: sccs,
      isCyclicScc: isCyclicScc,
      dagHeight: dagHeight,
      maxDagDepth: maxDagDepth,
    );
  }
}

// ---------------------------------------------------------------------------
// Main Code Emitter
// ---------------------------------------------------------------------------

final class _DartCodeEmitter {
  _DartCodeEmitter({
    required this.ir,
    required this.strategy,
    required this.binding,
    required this.standaloneClassName,
    required this.analysis,
  });

  final ScannerIr ir;
  final CodeStrategy strategy;
  final ScannerBindingSpec? binding;
  final String standaloneClassName;
  final _CodeIrAnalysis analysis;

  late final String _pfx = freshPrivatePrefix(
    binding != null
        ? reservedScannerNames(binding)
        : <String>{standaloneClassName},
  );

  // Classifier metadata for `CodeStrategy.classSwitch`.
  bool _hasClassifierAscii = false;
  bool _hasClassifierUnicodeFn = false;
  bool _usedClassifier = false;
  int _uniformNonAsciiEc = 1;
  Uint16List _asciiEcRaw = Uint16List(0);
  Uint16List _bmpHighRaw = Uint16List(0);
  Uint16List _bmpLowRaw = Uint16List(0);

  // `stateFunctions` metadata.
  _SccDecomposition? _sccs;
  bool _sfNeedsSrcField = false;
  bool _sfNeedsEndField = false;
  bool _sfNeedsCandEndField = false;

  String emit() {
    if (strategy == CodeStrategy.classSwitch &&
        analysis.hasAnyReachableAccept &&
        analysis.anyStateReadsChar) {
      _prepareClassSwitchTables();
    }
    if (strategy == CodeStrategy.stateFunctions &&
        analysis.hasAnyReachableAccept) {
      _sccs = _SccDecomposition.compute(ir, analysis);
    }

    if (binding != null) {
      return _emitBoundClass(binding!);
    }
    return _emitStandaloneClass();
  }

  void _prepareClassSwitchTables() {
    final k = ir.alphabet.classCount;
    if (k <= 2) {
      // Every UTF-16 code unit maps to class 1!
      _hasClassifierAscii = false;
      _hasClassifierUnicodeFn = false;
      _uniformNonAsciiEc = 1;
      return;
    }

    final ecOfUnit = Uint16List(65536);
    for (final r in ir.alphabet.ranges) {
      ecOfUnit.fillRange(r.start, r.end, r.classId);
    }
    _hasClassifierAscii = true;
    _asciiEcRaw = ecOfUnit.sublist(0, 128);

    final firstNonAscii = ecOfUnit[128];
    var uniform = true;
    for (var c = 129; c < 65536; c++) {
      if (ecOfUnit[c] != firstNonAscii) {
        uniform = false;
        break;
      }
    }
    if (uniform) {
      _hasClassifierUnicodeFn = false;
      _uniformNonAsciiEc = firstNonAscii;
      return;
    }

    _hasClassifierUnicodeFn = true;
    final blockIndexByKey = <String, int>{};
    final bmpHighCodes = Uint16List(1024);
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
      bmpHighCodes[block] = idx;
    }
    _bmpHighRaw = bmpHighCodes;
    _bmpLowRaw = Uint16List.fromList(bmpLowCodes);
  }

  void _emitClassifierMembers(StringBuffer out) {
    if (!_hasClassifierAscii || !_usedClassifier) {
      return;
    }
    out.writeln();
    final asciiDecl = '  static final ${_pfx}AsciiEc = ';
    final asciiExpr = formatDecodeScannerTableExpr(
      _asciiEcRaw,
      argIndent: 4,
      firstLinePrefixLength: asciiDecl.length,
    );
    out.writeln('$asciiDecl$asciiExpr;');
    if (_hasClassifierUnicodeFn) {
      final highDecl = '  static final ${_pfx}BmpHigh = ';
      final highExpr = formatDecodeScannerTableExpr(
        _bmpHighRaw,
        argIndent: 4,
        firstLinePrefixLength: highDecl.length,
      );
      out.writeln('$highDecl$highExpr;');
      final lowDecl = '  static final ${_pfx}BmpLow = ';
      final lowExpr = formatDecodeScannerTableExpr(
        _bmpLowRaw,
        argIndent: 4,
        firstLinePrefixLength: lowDecl.length,
      );
      out.writeln('$lowDecl$lowExpr;');
    }
  }

  String _classifyCharExpr(String cVar, _InlineEmitContext ctx) {
    if (!_hasClassifierAscii) {
      return '1';
    }
    _usedClassifier = true;
    if (!_hasClassifierUnicodeFn) {
      return '$cVar < 0x80 ? ${ctx.asciiEcVar}[$cVar] : $_uniformNonAsciiEc';
    }
    return '$cVar < 0x80 ? ${ctx.asciiEcVar}[$cVar] : '
        '${ctx.bmpLowVar}[(${ctx.bmpHighVar}[$cVar >> 6] << 6) | ($cVar & 0x3F)]';
  }

  // -------------------------------------------------------------------------
  // Top-level Bound vs Standalone Class Shells
  // -------------------------------------------------------------------------

  String _emitBoundClass(ScannerBindingSpec bind) {
    final out = StringBuffer();
    out.writeln(
      'final class ${bind.generatedClassName} extends ${bind.className} {',
    );
    emitBoundConstructorDecl(out, bind);

    final used = reservedScannerNames(bind);
    final endVar = freshLocalName('end', used);
    final startVar = freshLocalName('start', used);

    if (!analysis.hasAnyReachableAccept) {
      out.writeln();
      out.writeln('  @override');
      out.writeln('  ${boundScanReturnType(bind)} scan() {');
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
      if (!bind.isVoidScanner) {
        out.writeln('    return null;');
      }
      out.writeln('  }');
      out.writeln('}');
      return out.toString();
    }

    if (strategy == CodeStrategy.stateFunctions) {
      final helpersBuf = StringBuffer();
      _emitStateFunctionHelpers(helpersBuf, isBound: true);
      _emitStateFunctionFields(out, isBound: true);
      out.writeln();
      _emitBoundScanMethodStateFunctions(out, bind, used, startVar, endVar);
      out.write(helpersBuf);
      out.writeln('}');
      return out.toString();
    }

    final scanMethodBuf = StringBuffer();
    _emitBoundScanMethodInline(scanMethodBuf, bind, used, startVar, endVar);
    if (strategy == CodeStrategy.classSwitch) {
      _emitClassifierMembers(out);
    }
    out.writeln();
    out.write(scanMethodBuf);
    out.writeln('}');
    return out.toString();
  }

  String _emitStandaloneClass() {
    final out = StringBuffer();
    out.writeln('final class $standaloneClassName {');
    out.writeln('  $standaloneClassName();');

    if (!analysis.hasAnyReachableAccept) {
      out.writeln();
      out.writeln(
        '  ({int ruleId, int start, int end, List<(int, int)?> captures})?',
      );
      out.writeln('  matchAsPrefix(String source, [int start = 0]) {');
      out.writeln(
        "    RangeError.checkValueInInterval(start, 0, source.length, 'start');",
      );
      out.writeln('    return null;');
      out.writeln('  }');
      out.writeln();
      out.writeln(
        '  ({int ruleId, int start, int end, List<(int, int)?> captures})?',
      );
      out.writeln('  matchAt(String source, [int start = 0]) {');
      out.writeln(
        "    RangeError.checkValueInInterval(start, 0, source.length, 'start');",
      );
      out.writeln('    return null;');
      out.writeln('  }');
      out.writeln('}');
      return out.toString();
    }

    String emitEntryMethods() {
      final m = StringBuffer();
      m.writeln();
      m.writeln(
        '  ({int ruleId, int start, int end, List<(int, int)?> captures})?',
      );
      m.writeln('  matchAsPrefix(String source, [int start = 0]) {');
      m.writeln(
        "    RangeError.checkValueInInterval(start, 0, source.length, 'start');",
      );
      if (ir.unicode) {
        m.writeln('    if (start > 0 &&');
        m.writeln('        start < source.length &&');
        m.writeln(
          '        (source.codeUnitAt(start - 1) & 0xFC00) == 0xD800 &&',
        );
        m.writeln('        (source.codeUnitAt(start) & 0xFC00) == 0xDC00) {');
        m.writeln(
          '      return ${_pfx}MatchAt(source, start - 1) ?? '
          '${_pfx}MatchAt(source, start);',
        );
        m.writeln('    }');
      }
      m.writeln('    return ${_pfx}MatchAt(source, start);');
      m.writeln('  }');
      m.writeln();
      m.writeln(
        '  ({int ruleId, int start, int end, List<(int, int)?> captures})?',
      );
      m.writeln('  matchAt(String source, [int start = 0]) {');
      m.writeln(
        "    RangeError.checkValueInInterval(start, 0, source.length, 'start');",
      );
      m.writeln('    return ${_pfx}MatchAt(source, start);');
      m.writeln('  }');
      return m.toString();
    }

    if (strategy == CodeStrategy.stateFunctions) {
      final helpersBuf = StringBuffer();
      _emitStateFunctionHelpers(helpersBuf, isBound: false);
      _emitStateFunctionFields(out, isBound: false);
      out.write(emitEntryMethods());
      out.writeln();
      _emitStandaloneMatchAtStateFunctions(out);
      out.write(helpersBuf);
      out.writeln('}');
      return out.toString();
    }

    final matchAtBuf = StringBuffer();
    _emitStandaloneMatchAtInline(matchAtBuf);
    if (strategy == CodeStrategy.classSwitch) {
      _emitClassifierMembers(out);
    }
    out.write(emitEntryMethods());
    out.writeln();
    out.write(matchAtBuf);
    out.writeln('}');
    final classSrc = out.toString();
    if (strategy == CodeStrategy.classSwitch &&
        _hasClassifierAscii &&
        _usedClassifier) {
      return "import 'package:re2dart/re2dart.dart';\n\n$classSrc";
    }
    return classSrc;
  }

  // -------------------------------------------------------------------------
  // Inline Strategies (`loopSwitch`, `nestedIfs`, `classSwitch`)
  // -------------------------------------------------------------------------

  void _emitBoundScanMethodInline(
    StringBuffer out,
    ScannerBindingSpec bind,
    Set<String> used,
    String startVar,
    String endVar,
  ) {
    final posVar = freshLocalName('pos', used);
    final matchedRuleVar = freshLocalName('matchedRule', used);
    final markerVar = analysis.needsMarkerVar
        ? freshLocalName('marker', used)
        : '';
    final stateVar = freshLocalName('state', used);
    final loopLabel = freshLocalName('scanLoop', used);
    final endPosVar = freshLocalName('endPos', used);

    final workRegVars = <int, String>{
      for (final k in analysis.neededWorkRegs) k: freshLocalName('r$k', used),
    };
    final bestRegVars = <int, String>{
      for (final k in analysis.neededBestRegs)
        k: freshLocalName('bestR$k', used),
    };

    final ctx = _InlineEmitContext(
      srcExpr: 'source',
      startVar: startVar,
      endVar: endVar,
      posVar: posVar,
      matchedRuleVar: matchedRuleVar,
      markerVar: markerVar,
      stateVar: stateVar,
      loopLabel: loopLabel,
      workRegVars: workRegVars,
      bestRegVars: bestRegVars,
      usedLocals: used,
      reserveClassifierLocals: strategy == CodeStrategy.classSwitch,
    );

    final dfaBuf = StringBuffer();
    _emitInlineDfaCore(dfaBuf, ctx, indent: '      ');

    out.writeln('  @override');
    out.writeln('  ${boundScanReturnType(bind)} scan() {');
    out.writeln('    final $endVar = source.length;');
    if (strategy == CodeStrategy.classSwitch &&
        _hasClassifierAscii &&
        _usedClassifier) {
      out.writeln('    if (position >= $endVar) {');
      out.writeln(bind.isVoidScanner ? '      return;' : '      return null;');
      out.writeln('    }');
      out.writeln('    final ${ctx.asciiEcVar} = ${_pfx}AsciiEc;');
      if (_hasClassifierUnicodeFn) {
        out.writeln('    final ${ctx.bmpHighVar} = ${_pfx}BmpHigh;');
        out.writeln('    final ${ctx.bmpLowVar} = ${_pfx}BmpLow;');
      }
    }
    out.writeln('    while (position < $endVar) {');
    out.writeln('      final $startVar = position;');
    out.writeln('      var $posVar = $startVar;');
    out.writeln('      var $matchedRuleVar = -1;');
    if (analysis.needsMarkerVar) {
      out.writeln('      var $markerVar = -1;');
    }
    if (ctx.usedCandEndVar) {
      out.writeln('      var ${ctx.candEndVar} = -1;');
    }
    for (final k in analysis.neededWorkRegs) {
      out.writeln('      var ${workRegVars[k]!} = -1;');
    }
    for (final k in analysis.neededBestRegs) {
      out.writeln('      var ${bestRegVars[k]!} = -1;');
    }
    out.write(dfaBuf);
    out.writeln('      if ($matchedRuleVar < 0) {');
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

    final winRegs = analysis.useEffectiveEnd ? bestRegVars : workRegVars;
    _emitBoundRuleSwitch(
      out,
      bind: bind,
      srcExpr: 'source',
      startVar: startVar,
      matchedRuleVar: matchedRuleVar,
      endPosVar: endPosVar,
      fallbackEndVar: analysis.needsMarkerVar ? markerVar : posVar,
      winRegs: winRegs,
      usedLocals: used,
      indent: '      ',
    );
    out.writeln('    }');
    if (!bind.isVoidScanner) {
      out.writeln('    return null;');
    }
    out.writeln('  }');
  }

  void _emitStandaloneMatchAtInline(StringBuffer out) {
    final used = <String>{'source', 'start'};
    final endVar = freshLocalName('end', used);
    final posVar = freshLocalName('pos', used);
    final matchedRuleVar = freshLocalName('matchedRule', used);
    final markerVar = analysis.needsMarkerVar
        ? freshLocalName('marker', used)
        : '';
    final stateVar = freshLocalName('state', used);
    final loopLabel = freshLocalName('scanLoop', used);
    final endPosVar = freshLocalName('endPos', used);

    final workRegVars = <int, String>{
      for (final k in analysis.neededWorkRegs) k: freshLocalName('r$k', used),
    };
    final bestRegVars = <int, String>{
      for (final k in analysis.neededBestRegs)
        k: freshLocalName('bestR$k', used),
    };

    final ctx = _InlineEmitContext(
      srcExpr: 'source',
      startVar: 'start',
      endVar: endVar,
      posVar: posVar,
      matchedRuleVar: matchedRuleVar,
      markerVar: markerVar,
      stateVar: stateVar,
      loopLabel: loopLabel,
      workRegVars: workRegVars,
      bestRegVars: bestRegVars,
      usedLocals: used,
      reserveClassifierLocals: strategy == CodeStrategy.classSwitch,
    );

    final dfaBuf = StringBuffer();
    _emitInlineDfaCore(dfaBuf, ctx, indent: '    ');

    out.writeln(
      '  ({int ruleId, int start, int end, List<(int, int)?> captures})?',
    );
    out.writeln('  ${_pfx}MatchAt(String source, int start) {');
    if (ctx.usedEndVar) {
      out.writeln('    final $endVar = source.length;');
    }
    if (strategy == CodeStrategy.classSwitch &&
        _hasClassifierAscii &&
        _usedClassifier) {
      out.writeln('    final ${ctx.asciiEcVar} = ${_pfx}AsciiEc;');
      if (_hasClassifierUnicodeFn) {
        out.writeln('    final ${ctx.bmpHighVar} = ${_pfx}BmpHigh;');
        out.writeln('    final ${ctx.bmpLowVar} = ${_pfx}BmpLow;');
      }
    }
    out.writeln('    var $posVar = start;');
    out.writeln('    var $matchedRuleVar = -1;');
    if (analysis.needsMarkerVar) {
      out.writeln('    var $markerVar = -1;');
    }
    if (ctx.usedCandEndVar) {
      out.writeln('    var ${ctx.candEndVar} = -1;');
    }
    for (final k in analysis.neededWorkRegs) {
      out.writeln('    var ${workRegVars[k]!} = -1;');
    }
    for (final k in analysis.neededBestRegs) {
      out.writeln('    var ${bestRegVars[k]!} = -1;');
    }
    out.write(dfaBuf);
    out.writeln('    if ($matchedRuleVar < 0) {');
    out.writeln('      return null;');
    out.writeln('    }');

    final winRegs = analysis.useEffectiveEnd ? bestRegVars : workRegVars;
    _emitStandaloneReturnMatch(
      out,
      matchedRuleVar: matchedRuleVar,
      endPosVar: endPosVar,
      fallbackEndVar: analysis.needsMarkerVar ? markerVar : posVar,
      winRegs: winRegs,
      indent: '    ',
    );
    out.writeln('  }');
  }

  void _emitInlineDfaCore(
    StringBuffer out,
    _InlineEmitContext ctx, {
    required String indent,
  }) {
    // 1. Compute Kleene-eligible self-loop per reachable state.
    final kleeneEdgeOfState = List<_CoalescedEdge?>.filled(
      ir.states.length,
      null,
    );
    for (final sId in analysis.reachableIds) {
      kleeneEdgeOfState[sId] = _findKleeneSelfLoop(sId);
    }

    // 2. Compute forest-proven `inDegree == 1` tunneled states.
    final tunneled = _computeTunneledStates(kleeneEdgeOfState);
    final switchStates = <int>[
      for (final sId in analysis.reachableIds)
        if (!tunneled.contains(sId)) sId,
    ];

    // Check whether any non-Kleene edge sets `state = ...`.
    var anyEdgeSetsState = false;
    for (final sId in analysis.reachableIds) {
      final kleene = kleeneEdgeOfState[sId];
      for (final e in analysis.edgesByState[sId]) {
        if (identical(e, kleene)) continue;
        if (e.to != null && !tunneled.contains(e.to)) {
          anyEdgeSetsState = true;
          break;
        }
      }
      if (anyEdgeSetsState) break;
    }

    final singleRootNoLoop = switchStates.length == 1 && !anyEdgeSetsState;
    if (singleRootNoLoop) {
      final rootId = switchStates.single;
      final bodyBuf = StringBuffer();
      _emitInlineStateBody(
        bodyBuf,
        rootId,
        ctx,
        kleeneEdgeOfState: kleeneEdgeOfState,
        tunneled: tunneled,
        activeLocals: Set<String>.of(ctx.usedLocals),
        singleRootTopLevel: true,
        depth: 0,
        indent: '$indent  ',
      );
      if (ctx.usedLoopLabel) {
        out.writeln('$indent${ctx.loopLabel}: {');
        out.write(bodyBuf);
        out.writeln('$indent}');
      } else {
        final unwrappedBuf = StringBuffer();
        _emitInlineStateBody(
          unwrappedBuf,
          rootId,
          ctx,
          kleeneEdgeOfState: kleeneEdgeOfState,
          tunneled: tunneled,
          activeLocals: Set<String>.of(ctx.usedLocals),
          singleRootTopLevel: true,
          depth: 0,
          indent: indent,
        );
        out.write(unwrappedBuf);
      }
      return;
    }

    _emitStartStateInit(
      out,
      srcExpr: ctx.srcExpr,
      startVar: ctx.startVar,
      stateVar: ctx.stateVar,
      usedLocals: ctx.usedLocals,
      indent: indent,
    );

    final loopBodyBuf = StringBuffer();
    loopBodyBuf.writeln('$indent  switch (${ctx.stateVar}) {');
    for (var i = 0; i < switchStates.length; i++) {
      final sId = switchStates[i];
      final isLast = i == switchStates.length - 1;
      // Use `default:` on the last reachable state so Dart's non-exhaustive
      // `switch (int)` requires no synthetic unreachable arm!
      if (isLast) {
        loopBodyBuf.writeln('$indent    default:');
      } else {
        loopBodyBuf.writeln('$indent    case $sId:');
      }
      _emitInlineStateBody(
        loopBodyBuf,
        sId,
        ctx,
        kleeneEdgeOfState: kleeneEdgeOfState,
        tunneled: tunneled,
        activeLocals: Set<String>.of(ctx.usedLocals),
        singleRootTopLevel: false,
        depth: 0,
        indent: '$indent      ',
      );
    }
    loopBodyBuf.writeln('$indent  }');

    if (ctx.usedLoopLabel) {
      out.writeln('$indent${ctx.loopLabel}:');
    }
    out.writeln('${indent}while (true) {');
    out.write(loopBodyBuf);
    out.writeln('$indent}');
  }

  _CoalescedEdge? _findKleeneSelfLoop(int sId) {
    final s = ir.states[sId];
    // Eligible iff `!s.saveMarker` OR (`s.saveMarker && effFinalTagCmd == 0 && !useEffectiveEnd`).
    if (s.saveMarker &&
        (analysis.effCmd(s.finalTagCmd) != 0 || analysis.useEffectiveEnd)) {
      return null;
    }
    for (final e in analysis.edgesByState[sId]) {
      if (e.to == sId && e.effTagCmd == 0 && e.lookaheadAcceptRule == null) {
        if (strategy == CodeStrategy.classSwitch) {
          final otherCount = (ir.alphabet.classCount - 1) - e.classIds.length;
          if (math.min(e.classIds.length, otherCount) <= _maxKleeneRangeTerms) {
            return e;
          }
        } else {
          final comp = _complementInclusive16(e.ranges);
          if (math.min(e.ranges.length, comp.length) <= _maxKleeneRangeTerms) {
            return e;
          }
        }
      }
    }
    return null;
  }

  bool _usesBstForState(
    List<_CoalescedEdge> allEdges,
    _CoalescedEdge? excludedKleene,
  ) {
    if (strategy == CodeStrategy.nestedIfs) {
      return true;
    }
    if (strategy != CodeStrategy.loopSwitch) {
      return false;
    }
    final remEdges = excludedKleene == null
        ? allEdges
        : <_CoalescedEdge>[
            for (final e in allEdges)
              if (!identical(e, excludedKleene)) e,
          ];
    final covered = <(int, int)>[
      if (excludedKleene != null) ...excludedKleene.ranges,
      for (final e in remEdges) ...e.ranges,
    ]..sort((a, b) => a.$1.compareTo(b.$1));
    final deadIntervals = _complementInclusive16(
      _mergeInclusiveIntervals(covered),
    );
    _CoalescedEdge? defaultEdge;
    var defaultIntervalCount = deadIntervals.length;
    for (final e in remEdges) {
      if (e.ranges.length > defaultIntervalCount) {
        defaultEdge = e;
        defaultIntervalCount = e.ranges.length;
      }
    }
    var nonDefaultIntervalCount = defaultEdge == null
        ? 0
        : deadIntervals.length;
    for (final e in remEdges) {
      if (!identical(e, defaultEdge)) {
        nonDefaultIntervalCount += e.ranges.length;
      }
    }
    return nonDefaultIntervalCount > _maxRelationalSwitchIntervals;
  }

  Set<int> _computeTunneledStates(List<_CoalescedEdge?> kleeneEdgeOfState) {
    final n = ir.states.length;
    final inCount = Int32List(n);
    final hasNonKleeneSelf = List<bool>.filled(n, false);

    for (final u in analysis.reachableIds) {
      final kleene = kleeneEdgeOfState[u];
      final allEdges = analysis.edgesByState[u];
      if (_usesBstForState(allEdges, kleene)) {
        final spans = _buildCharSpans(
          allEdges,
          excludeEdge: kleene,
        );
        // Mirror sandwich optimization when counting leaf occurrences:
        // `[outer, mid, outer]` emits `<outer>` once!
        if (spans.length == 3 && identical(spans[0].edge, spans[2].edge)) {
          for (final sp in <_CharSpan>[spans[1], spans[0]]) {
            final to = sp.edge?.to;
            if (to != null) {
              if (to == u) {
                hasNonKleeneSelf[u] = true;
              }
              inCount[to]++;
            }
          }
        } else {
          for (final sp in spans) {
            final to = sp.edge?.to;
            if (to != null) {
              if (to == u) {
                hasNonKleeneSelf[u] = true;
              }
              inCount[to]++;
            }
          }
        }
      } else {
        for (final e in analysis.edgesByState[u]) {
          if (identical(e, kleene)) continue;
          final to = e.to;
          if (to == null) continue;
          if (to == u) {
            hasNonKleeneSelf[u] = true;
          }
          inCount[to]++;
        }
      }
    }

    bool isEligible(int q) =>
        analysis.isReachable[q] &&
        !analysis.distinctStarts.contains(q) &&
        inCount[q] == 1 &&
        !hasNonKleeneSelf[q];

    final tunneled = <int>{};
    void visitChildren(int u, int depth) {
      if (depth >= _maxTunnelDepth) {
        return;
      }
      final kleene = kleeneEdgeOfState[u];
      for (final e in analysis.edgesByState[u]) {
        if (identical(e, kleene)) continue;
        final to = e.to;
        if (to != null && isEligible(to) && tunneled.add(to)) {
          visitChildren(to, depth + 1);
        }
      }
    }

    for (final root in analysis.reachableIds) {
      if (!isEligible(root)) {
        visitChildren(root, 0);
      }
    }
    return tunneled;
  }

  void _emitInlineStateBody(
    StringBuffer out,
    int sId,
    _InlineEmitContext ctx, {
    required List<_CoalescedEdge?> kleeneEdgeOfState,
    required Set<int> tunneled,
    required Set<String> activeLocals,
    required bool singleRootTopLevel,
    required int depth,
    required String indent,
  }) {
    final s = ir.states[sId];
    final allEdges = analysis.edgesByState[sId];
    final kleene = kleeneEdgeOfState[sId];

    // 1. Entry `saveMarker` (unless deferred past pure Kleene self-loop).
    if (s.saveMarker && kleene == null) {
      _emitRecordAcceptInline(
        out,
        ruleId: s.acceptRule!,
        rawTagCmd: s.finalTagCmd,
        ctx: ctx,
        indent: indent,
      );
    }

    // 2. Optional Kleene self-loop acceleration.
    if (kleene != null) {
      _emitKleeneLoopInline(
        out,
        kleene,
        ctx,
        activeLocals: activeLocals,
        depth: depth,
        indent: indent,
      );
      if (s.saveMarker) {
        // Subcase 2: `effCmd(s.finalTagCmd) == 0 && !useEffectiveEnd` holds.
        out.writeln('$indent${ctx.matchedRuleVar} = ${s.acceptRule!};');
        out.writeln('$indent${ctx.markerVar} = ${ctx.posVar};');
      }
    }

    final remEdges = kleene == null
        ? allEdges
        : <_CoalescedEdge>[
            for (final e in allEdges)
              if (!identical(e, kleene)) e,
          ];

    // 3. Leaf state (zero remaining non-dead transitions).
    if (remEdges.isEmpty) {
      if (!s.saveMarker) {
        if (s.acceptRule != null) {
          // By `ScannerIr.validate()`, `eofAcceptRule == acceptRule` and
          // `eofTagCmd == finalTagCmd`, so EOF and dead-arc are identical!
          _emitRecordAcceptInline(
            out,
            ruleId: s.acceptRule!,
            rawTagCmd: s.finalTagCmd,
            ctx: ctx,
            indent: indent,
          );
        } else if (s.eofAcceptRule != null) {
          ctx.usedEndVar = true;
          out.writeln('${indent}if (${ctx.posVar} >= ${ctx.endVar}) {');
          _emitRecordAcceptInline(
            out,
            ruleId: s.eofAcceptRule!,
            rawTagCmd: s.eofTagCmd,
            ctx: ctx,
            indent: '$indent  ',
          );
          out.writeln('$indent}');
        }
      }
      if (!(singleRootTopLevel && depth == 0)) {
        ctx.usedLoopLabel = true;
        out.writeln('${indent}break ${ctx.loopLabel};');
      }
      return;
    }

    // 4. Non-leaf state hoisted EOF check (Decision #4: `!s.saveMarker` guard).
    ctx.usedEndVar = true;
    out.writeln('${indent}if (${ctx.posVar} >= ${ctx.endVar}) {');
    if (!s.saveMarker && s.eofAcceptRule != null) {
      _emitRecordAcceptInline(
        out,
        ruleId: s.eofAcceptRule!,
        rawTagCmd: s.eofTagCmd,
        ctx: ctx,
        indent: '$indent  ',
      );
    }
    ctx.usedLoopLabel = true;
    out.writeln('$indent  break ${ctx.loopLabel};');
    out.writeln('$indent}');

    // 5. Character dispatch (`loopSwitch`, `nestedIfs`, `classSwitch`).
    var childLocals = activeLocals;
    void emitOutcome(_CoalescedEdge? edge, String branchIndent) {
      if (edge == null) {
        // Pure dead transition.
        if (!s.saveMarker && s.acceptRule != null) {
          _emitRecordAcceptInline(
            out,
            ruleId: s.acceptRule!,
            rawTagCmd: s.finalTagCmd,
            ctx: ctx,
            indent: branchIndent,
          );
        }
        ctx.usedLoopLabel = true;
        out.writeln('${branchIndent}break ${ctx.loopLabel};');
        return;
      }
      if (edge.lookaheadAcceptRule != null) {
        _emitRecordAcceptFromEffCmdInline(
          out,
          ruleId: edge.lookaheadAcceptRule!,
          effTagCmd: edge.effLookaheadTagCmd,
          ctx: ctx,
          indent: branchIndent,
        );
      }
      if (edge.to == null) {
        ctx.usedLoopLabel = true;
        out.writeln('${branchIndent}break ${ctx.loopLabel};');
        return;
      }
      _emitTagOpsInline(out, edge.effTagCmd, ctx, indent: branchIndent);
      out.writeln('$branchIndent${ctx.posVar}++;');
      final target = edge.to!;
      if (tunneled.contains(target)) {
        _emitInlineStateBody(
          out,
          target,
          ctx,
          kleeneEdgeOfState: kleeneEdgeOfState,
          tunneled: tunneled,
          activeLocals: Set<String>.of(childLocals),
          singleRootTopLevel: false,
          depth: depth + 1,
          indent: branchIndent,
        );
      } else {
        out.writeln('$branchIndent${ctx.stateVar} = $target;');
      }
    }

    // Check if single edge covers the entire remaining domain.
    final fullDomainCovered = kleene == null
        ? (remEdges.length == 1 &&
              remEdges[0].ranges.length == 1 &&
              remEdges[0].ranges[0] == (0, 0xFFFF))
        : (remEdges.length == 1 &&
              _coversComplement(remEdges[0].ranges, kleene.ranges));
    if (fullDomainCovered) {
      emitOutcome(remEdges[0], indent);
      return;
    }

    final branchLocals = Set<String>.of(activeLocals);
    childLocals = branchLocals;
    final cVar = freshLocalName(
      depth == 0 ? 'c' : 'c$depth',
      branchLocals,
    );
    out.writeln(
      '${indent}final $cVar = ${ctx.srcExpr}.codeUnitAt(${ctx.posVar});',
    );

    switch (strategy) {
      case CodeStrategy.loopSwitch:
        _emitRelationalSwitchOrBst(
          out,
          cVar: cVar,
          edges: remEdges,
          excludedKleene: kleene,
          emitOutcome: emitOutcome,
          indent: indent,
        );
      case CodeStrategy.nestedIfs:
        final spans = _buildCharSpans(remEdges, excludeEdge: kleene);
        _emitBst(
          out,
          cVar: cVar,
          spans: spans,
          loIdx: 0,
          hiIdx: spans.length - 1,
          emitOutcome: emitOutcome,
          indent: indent,
        );
      case CodeStrategy.classSwitch:
        final ecVar = freshLocalName(
          depth == 0 ? 'ec' : 'ec$depth',
          branchLocals,
        );
        out.writeln('${indent}final $ecVar = ${_classifyCharExpr(cVar, ctx)};');
        _emitDenseClassSwitch(
          out,
          ecVar: ecVar,
          edges: remEdges,
          excludedKleene: kleene,
          emitOutcome: emitOutcome,
          indent: indent,
        );
      case CodeStrategy.stateFunctions:
        throw StateError('Unreachable in inline emitter');
    }
  }

  void _emitKleeneLoopInline(
    StringBuffer out,
    _CoalescedEdge kleene,
    _InlineEmitContext ctx, {
    required Set<String> activeLocals,
    required int depth,
    required String indent,
  }) {
    ctx.usedEndVar = true;
    if (kleene.ranges.length == 1 && kleene.ranges[0] == (0, 0xFFFF)) {
      out.writeln('$indent${ctx.posVar} = ${ctx.endVar};');
      return;
    }
    final kleeneLocals = Set<String>.of(activeLocals);
    final cVar = freshLocalName(
      depth == 0 ? 'kc' : 'kc$depth',
      kleeneLocals,
    );
    out.writeln('${indent}while (${ctx.posVar} < ${ctx.endVar}) {');
    out.writeln(
      '$indent  final $cVar = ${ctx.srcExpr}.codeUnitAt(${ctx.posVar});',
    );
    if (strategy == CodeStrategy.classSwitch) {
      final ecVar = freshLocalName(
        depth == 0 ? 'kec' : 'kec$depth',
        kleeneLocals,
      );
      out.writeln(
        '$indent  final $ecVar = ${_classifyCharExpr(cVar, ctx)};',
      );
      final breakCond = _buildClassNotInCond(ecVar, kleene.classIds);
      out.writeln('$indent  if ($breakCond) {');
      out.writeln('$indent    break;');
      out.writeln('$indent  }');
    } else {
      final breakCond = _buildRangeBreakCond(cVar, kleene.ranges);
      out.writeln('$indent  if ($breakCond) {');
      out.writeln('$indent    break;');
      out.writeln('$indent  }');
    }
    out.writeln('$indent  ${ctx.posVar}++;');
    out.writeln('$indent}');
  }

  // -------------------------------------------------------------------------
  // `CodeStrategy.stateFunctions` Backend
  // -------------------------------------------------------------------------

  void _emitStateFunctionFields(StringBuffer out, {required bool isBound}) {
    if (!isBound && _sfNeedsSrcField) {
      out.writeln("  String ${_pfx}Src = '';");
    }
    if (_sfNeedsEndField) {
      out.writeln('  int ${_pfx}End = 0;');
    }
    out.writeln('  int ${_pfx}Pos = 0;');
    out.writeln('  int ${_pfx}MatchedRule = -1;');
    if (analysis.needsMarkerVar) {
      out.writeln('  int ${_pfx}Marker = -1;');
    }
    if (_sfNeedsCandEndField) {
      out.writeln('  int ${_pfx}CandEnd = -1;');
    }
    for (final k in analysis.neededWorkRegs) {
      out.writeln('  int ${_pfx}R$k = -1;');
    }
    for (final k in analysis.neededBestRegs) {
      out.writeln('  int ${_pfx}BestR$k = -1;');
    }
  }

  void _emitBoundScanMethodStateFunctions(
    StringBuffer out,
    ScannerBindingSpec bind,
    Set<String> used,
    String startVar,
    String endVar,
  ) {
    final sccs = _sccs!;
    final useTrampoline = sccs.maxDagDepth >= _maxDirectStateFunctionDepth;
    final stateVar = freshLocalName('state', used);
    final endPosVar = freshLocalName('endPos', used);

    out.writeln('  @override');
    out.writeln('  ${boundScanReturnType(bind)} scan() {');
    out.writeln('    final $endVar = source.length;');
    if (_sfNeedsEndField) {
      out.writeln('    ${_pfx}End = $endVar;');
    }
    out.writeln('    while (position < $endVar) {');
    out.writeln('      final $startVar = position;');
    out.writeln('      ${_pfx}Pos = $startVar;');
    out.writeln('      ${_pfx}MatchedRule = -1;');
    if (analysis.needsMarkerVar) {
      out.writeln('      ${_pfx}Marker = -1;');
    }
    for (final k in analysis.neededWorkRegs) {
      out.writeln('      ${_pfx}R$k = -1;');
    }
    for (final k in analysis.neededBestRegs) {
      out.writeln('      ${_pfx}BestR$k = -1;');
    }

    _emitStateFunctionsEntryDispatch(
      out,
      sccs: sccs,
      useTrampoline: useTrampoline,
      srcExpr: 'source',
      startVar: startVar,
      stateVar: stateVar,
      usedLocals: used,
      indent: '      ',
    );

    out.writeln('      if (${_pfx}MatchedRule < 0) {');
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

    // Snapshot winning registers into local variables BEFORE invoking user
    // `@ScanRule` actions so re-entrant `scan()` calls never clobber captures!
    final winPrefix = analysis.useEffectiveEnd ? '${_pfx}BestR' : '${_pfx}R';
    final snapRegs = <int, String>{};
    for (final k
        in analysis.useEffectiveEnd
            ? analysis.neededBestRegs
            : analysis.neededWorkRegs) {
      final snap = freshLocalName('capR$k', used);
      out.writeln('      final $snap = $winPrefix$k;');
      snapRegs[k] = snap;
    }

    _emitBoundRuleSwitch(
      out,
      bind: bind,
      srcExpr: 'source',
      startVar: startVar,
      matchedRuleVar: '${_pfx}MatchedRule',
      endPosVar: endPosVar,
      fallbackEndVar: analysis.needsMarkerVar ? '${_pfx}Marker' : '${_pfx}Pos',
      winRegs: snapRegs,
      usedLocals: used,
      indent: '      ',
    );
    out.writeln('    }');
    if (!bind.isVoidScanner) {
      out.writeln('    return null;');
    }
    out.writeln('  }');
  }

  void _emitStandaloneMatchAtStateFunctions(StringBuffer out) {
    final sccs = _sccs!;
    final useTrampoline = sccs.maxDagDepth >= _maxDirectStateFunctionDepth;
    final used = <String>{'source', 'start'};
    final stateVar = freshLocalName('state', used);
    final endPosVar = freshLocalName('endPos', used);

    out.writeln(
      '  ({int ruleId, int start, int end, List<(int, int)?> captures})?',
    );
    out.writeln('  ${_pfx}MatchAt(String source, int start) {');
    if (_sfNeedsSrcField) {
      out.writeln('    ${_pfx}Src = source;');
    }
    if (_sfNeedsEndField) {
      out.writeln('    ${_pfx}End = source.length;');
    }
    out.writeln('    ${_pfx}Pos = start;');
    out.writeln('    ${_pfx}MatchedRule = -1;');
    if (analysis.needsMarkerVar) {
      out.writeln('    ${_pfx}Marker = -1;');
    }
    for (final k in analysis.neededWorkRegs) {
      out.writeln('    ${_pfx}R$k = -1;');
    }
    for (final k in analysis.neededBestRegs) {
      out.writeln('    ${_pfx}BestR$k = -1;');
    }

    _emitStateFunctionsEntryDispatch(
      out,
      sccs: sccs,
      useTrampoline: useTrampoline,
      srcExpr: 'source',
      startVar: 'start',
      stateVar: stateVar,
      usedLocals: used,
      indent: '    ',
    );

    if (_sfNeedsSrcField) {
      out.writeln("    ${_pfx}Src = '';");
    }
    out.writeln('    if (${_pfx}MatchedRule < 0) {');
    out.writeln('      return null;');
    out.writeln('    }');

    final winRegs = <int, String>{
      for (final k
          in analysis.useEffectiveEnd
              ? analysis.neededBestRegs
              : analysis.neededWorkRegs)
        k: analysis.useEffectiveEnd ? '${_pfx}BestR$k' : '${_pfx}R$k',
    };
    _emitStandaloneReturnMatch(
      out,
      matchedRuleVar: '${_pfx}MatchedRule',
      endPosVar: endPosVar,
      fallbackEndVar: analysis.needsMarkerVar ? '${_pfx}Marker' : '${_pfx}Pos',
      winRegs: winRegs,
      indent: '    ',
    );
    out.writeln('  }');
  }

  void _emitStateFunctionsEntryDispatch(
    StringBuffer out, {
    required _SccDecomposition sccs,
    required bool useTrampoline,
    required String srcExpr,
    required String startVar,
    required String stateVar,
    required Set<String> usedLocals,
    required String indent,
  }) {
    String callTarget(int sId) {
      final sccId = sccs.sccOfState[sId];
      final members = sccs.sccs[sccId];
      return members.length == 1 ? '${_pfx}St$sId()' : '${_pfx}Scc$sccId($sId)';
    }

    if (useTrampoline) {
      _emitStartStateInit(
        out,
        srcExpr: srcExpr,
        startVar: startVar,
        stateVar: stateVar,
        usedLocals: usedLocals,
        indent: indent,
      );
      out.writeln('${indent}while ($stateVar >= 0) {');
      out.writeln('$indent  $stateVar = switch ($stateVar) {');
      for (final sId in analysis.reachableIds) {
        out.writeln('$indent    $sId => ${callTarget(sId)},');
      }
      out.writeln('$indent    _ => -1,');
      out.writeln('$indent  };');
      out.writeln('$indent}');
      return;
    }

    if (analysis.distinctStarts.length == 1) {
      out.writeln('$indent${callTarget(analysis.sSoi)};');
      return;
    }

    _emitStartStateInit(
      out,
      srcExpr: srcExpr,
      startVar: startVar,
      stateVar: stateVar,
      usedLocals: usedLocals,
      indent: indent,
    );
    final startsList = analysis.distinctStarts.toList()..sort();
    out.writeln('${indent}switch ($stateVar) {');
    for (var i = 0; i < startsList.length; i++) {
      final sId = startsList[i];
      if (i == startsList.length - 1) {
        out.writeln('$indent  default:');
      } else {
        out.writeln('$indent  case $sId:');
      }
      out.writeln('$indent    ${callTarget(sId)};');
    }
    out.writeln('$indent}');
  }

  void _emitStateFunctionHelpers(StringBuffer out, {required bool isBound}) {
    final sccs = _sccs!;
    final useTrampoline = sccs.maxDagDepth >= _maxDirectStateFunctionDepth;
    final srcExpr = isBound ? 'source' : '${_pfx}Src';
    final retType = useTrampoline ? 'int' : 'void';
    final doneStmt = useTrampoline ? 'return -1;' : 'return;';

    String callDownstream(int targetState) {
      if (useTrampoline) {
        return 'return $targetState;';
      }
      final targetScc = sccs.sccOfState[targetState];
      if (sccs.sccs[targetScc].length == 1) {
        return '${_pfx}St$targetState(); return;';
      }
      return '${_pfx}Scc$targetScc($targetState); return;';
    }

    for (var sccId = 0; sccId < sccs.sccs.length; sccId++) {
      final members = sccs.sccs[sccId];
      final cyclic = sccs.isCyclicScc[sccId];

      if (members.length == 1) {
        final sId = members[0];
        final s = ir.states[sId];
        final allEdges = analysis.edgesByState[sId];
        final kleene = _findKleeneSelfLoop(sId);
        final hasOtherSelfLoop = allEdges.any(
          (e) => !identical(e, kleene) && e.to == sId,
        );

        out.writeln();
        if (!cyclic &&
            !useTrampoline &&
            s.transitions.length <= 32 &&
            sccs.dagHeight[sccId] <= 8) {
          out.writeln("  @pragma('vm:prefer-inline')");
        }
        out.writeln('  $retType ${_pfx}St$sId() {');
        if (hasOtherSelfLoop) {
          out.writeln('    while (true) {');
          _emitStateFunctionSingleBody(
            out,
            sId: sId,
            kleene: null,
            srcExpr: srcExpr,
            doneStmt: doneStmt,
            onSelfTransition: null, // implicit loop continue at end of switch!
            callDownstream: callDownstream,
            indent: '      ',
          );
          out.writeln('    }');
        } else {
          _emitStateFunctionSingleBody(
            out,
            sId: sId,
            kleene: kleene,
            srcExpr: srcExpr,
            doneStmt: doneStmt,
            onSelfTransition: null,
            callDownstream: callDownstream,
            indent: '    ',
          );
        }
        out.writeln('  }');
      } else {
        out.writeln();
        out.writeln('  $retType ${_pfx}Scc$sccId(int state) {');
        out.writeln('    while (true) {');
        out.writeln('      switch (state) {');
        for (var i = 0; i < members.length; i++) {
          final sId = members[i];
          if (i == members.length - 1) {
            out.writeln('        default:');
          } else {
            out.writeln('        case $sId:');
          }
          _emitStateFunctionSccMemberBody(
            out,
            sId: sId,
            sccId: sccId,
            sccs: sccs,
            srcExpr: srcExpr,
            doneStmt: doneStmt,
            callDownstream: callDownstream,
            indent: '          ',
          );
        }
        out.writeln('      }');
        out.writeln('    }');
        out.writeln('  }');
      }
    }
  }

  void _emitStateFunctionSingleBody(
    StringBuffer out, {
    required int sId,
    required _CoalescedEdge? kleene,
    required String srcExpr,
    required String doneStmt,
    required String? onSelfTransition,
    required String Function(int) callDownstream,
    required String indent,
  }) {
    final s = ir.states[sId];
    final allEdges = analysis.edgesByState[sId];

    if (s.saveMarker && kleene == null) {
      _emitRecordAcceptFields(
        out,
        ruleId: s.acceptRule!,
        rawTagCmd: s.finalTagCmd,
        indent: indent,
      );
    }

    if (kleene != null) {
      _sfNeedsEndField = true;
      if (kleene.ranges.length == 1 && kleene.ranges[0] == (0, 0xFFFF)) {
        out.writeln('$indent${_pfx}Pos = ${_pfx}End;');
      } else {
        _sfNeedsSrcField = true;
        out.writeln('${indent}while (${_pfx}Pos < ${_pfx}End) {');
        out.writeln('$indent  final kc = $srcExpr.codeUnitAt(${_pfx}Pos);');
        final breakCond = _buildRangeBreakCond('kc', kleene.ranges);
        out.writeln('$indent  if ($breakCond) {');
        out.writeln('$indent    break;');
        out.writeln('$indent  }');
        out.writeln('$indent  ${_pfx}Pos++;');
        out.writeln('$indent}');
      }
      if (s.saveMarker) {
        out.writeln('$indent${_pfx}MatchedRule = ${s.acceptRule!};');
        out.writeln('$indent${_pfx}Marker = ${_pfx}Pos;');
      }
    }

    final remEdges = kleene == null
        ? allEdges
        : <_CoalescedEdge>[
            for (final e in allEdges)
              if (!identical(e, kleene)) e,
          ];

    if (remEdges.isEmpty) {
      if (!s.saveMarker) {
        if (s.acceptRule != null) {
          _emitRecordAcceptFields(
            out,
            ruleId: s.acceptRule!,
            rawTagCmd: s.finalTagCmd,
            indent: indent,
          );
        } else if (s.eofAcceptRule != null) {
          _sfNeedsEndField = true;
          out.writeln('${indent}if (${_pfx}Pos >= ${_pfx}End) {');
          _emitRecordAcceptFields(
            out,
            ruleId: s.eofAcceptRule!,
            rawTagCmd: s.eofTagCmd,
            indent: '$indent  ',
          );
          out.writeln('$indent}');
        }
      }
      out.writeln('$indent$doneStmt');
      return;
    }

    _sfNeedsEndField = true;
    out.writeln('${indent}if (${_pfx}Pos >= ${_pfx}End) {');
    if (!s.saveMarker && s.eofAcceptRule != null) {
      _emitRecordAcceptFields(
        out,
        ruleId: s.eofAcceptRule!,
        rawTagCmd: s.eofTagCmd,
        indent: '$indent  ',
      );
    }
    out.writeln('$indent  $doneStmt');
    out.writeln('$indent}');

    void emitOutcome(_CoalescedEdge? edge, String branchIndent) {
      if (edge == null) {
        if (!s.saveMarker && s.acceptRule != null) {
          _emitRecordAcceptFields(
            out,
            ruleId: s.acceptRule!,
            rawTagCmd: s.finalTagCmd,
            indent: branchIndent,
          );
        }
        out.writeln('$branchIndent$doneStmt');
        return;
      }
      if (edge.lookaheadAcceptRule != null) {
        _emitRecordAcceptFromEffCmdFields(
          out,
          ruleId: edge.lookaheadAcceptRule!,
          effTagCmd: edge.effLookaheadTagCmd,
          indent: branchIndent,
        );
      }
      if (edge.to == null) {
        out.writeln('$branchIndent$doneStmt');
        return;
      }
      _emitTagOpsFields(out, edge.effTagCmd, indent: branchIndent);
      out.writeln('$branchIndent${_pfx}Pos++;');
      final target = edge.to!;
      if (target == sId) {
        if (onSelfTransition != null) {
          out.writeln('$branchIndent$onSelfTransition');
        }
      } else {
        for (final stmt in callDownstream(target).split('; ')) {
          final trimmed = stmt.endsWith(';') ? stmt : '$stmt;';
          out.writeln('$branchIndent$trimmed');
        }
      }
    }

    final fullDomainCovered = kleene == null
        ? (remEdges.length == 1 &&
              remEdges[0].ranges.length == 1 &&
              remEdges[0].ranges[0] == (0, 0xFFFF))
        : (remEdges.length == 1 &&
              _coversComplement(remEdges[0].ranges, kleene.ranges));
    if (fullDomainCovered) {
      emitOutcome(remEdges[0], indent);
      return;
    }

    _sfNeedsSrcField = true;
    out.writeln('${indent}final c = $srcExpr.codeUnitAt(${_pfx}Pos);');
    _emitRelationalSwitchOrBst(
      out,
      cVar: 'c',
      edges: remEdges,
      excludedKleene: kleene,
      emitOutcome: emitOutcome,
      indent: indent,
    );
  }

  void _emitStateFunctionSccMemberBody(
    StringBuffer out, {
    required int sId,
    required int sccId,
    required _SccDecomposition sccs,
    required String srcExpr,
    required String doneStmt,
    required String Function(int) callDownstream,
    required String indent,
  }) {
    final s = ir.states[sId];
    final allEdges = analysis.edgesByState[sId];
    final kleene = _findKleeneSelfLoop(sId);

    if (s.saveMarker && kleene == null) {
      _emitRecordAcceptFields(
        out,
        ruleId: s.acceptRule!,
        rawTagCmd: s.finalTagCmd,
        indent: indent,
      );
    }

    if (kleene != null) {
      _sfNeedsEndField = true;
      if (kleene.ranges.length == 1 && kleene.ranges[0] == (0, 0xFFFF)) {
        out.writeln('$indent${_pfx}Pos = ${_pfx}End;');
      } else {
        _sfNeedsSrcField = true;
        out.writeln('${indent}while (${_pfx}Pos < ${_pfx}End) {');
        out.writeln('$indent  final kc = $srcExpr.codeUnitAt(${_pfx}Pos);');
        final breakCond = _buildRangeBreakCond('kc', kleene.ranges);
        out.writeln('$indent  if ($breakCond) {');
        out.writeln('$indent    break;');
        out.writeln('$indent  }');
        out.writeln('$indent  ${_pfx}Pos++;');
        out.writeln('$indent}');
      }
      if (s.saveMarker) {
        out.writeln('$indent${_pfx}MatchedRule = ${s.acceptRule!};');
        out.writeln('$indent${_pfx}Marker = ${_pfx}Pos;');
      }
    }

    final remEdges = kleene == null
        ? allEdges
        : <_CoalescedEdge>[
            for (final e in allEdges)
              if (!identical(e, kleene)) e,
          ];

    if (remEdges.isEmpty) {
      if (!s.saveMarker) {
        if (s.acceptRule != null) {
          _emitRecordAcceptFields(
            out,
            ruleId: s.acceptRule!,
            rawTagCmd: s.finalTagCmd,
            indent: indent,
          );
        } else if (s.eofAcceptRule != null) {
          _sfNeedsEndField = true;
          out.writeln('${indent}if (${_pfx}Pos >= ${_pfx}End) {');
          _emitRecordAcceptFields(
            out,
            ruleId: s.eofAcceptRule!,
            rawTagCmd: s.eofTagCmd,
            indent: '$indent  ',
          );
          out.writeln('$indent}');
        }
      }
      out.writeln('$indent$doneStmt');
      return;
    }

    _sfNeedsEndField = true;
    out.writeln('${indent}if (${_pfx}Pos >= ${_pfx}End) {');
    if (!s.saveMarker && s.eofAcceptRule != null) {
      _emitRecordAcceptFields(
        out,
        ruleId: s.eofAcceptRule!,
        rawTagCmd: s.eofTagCmd,
        indent: '$indent  ',
      );
    }
    out.writeln('$indent  $doneStmt');
    out.writeln('$indent}');

    void emitOutcome(_CoalescedEdge? edge, String branchIndent) {
      if (edge == null) {
        if (!s.saveMarker && s.acceptRule != null) {
          _emitRecordAcceptFields(
            out,
            ruleId: s.acceptRule!,
            rawTagCmd: s.finalTagCmd,
            indent: branchIndent,
          );
        }
        out.writeln('$branchIndent$doneStmt');
        return;
      }
      if (edge.lookaheadAcceptRule != null) {
        _emitRecordAcceptFromEffCmdFields(
          out,
          ruleId: edge.lookaheadAcceptRule!,
          effTagCmd: edge.effLookaheadTagCmd,
          indent: branchIndent,
        );
      }
      if (edge.to == null) {
        out.writeln('$branchIndent$doneStmt');
        return;
      }
      _emitTagOpsFields(out, edge.effTagCmd, indent: branchIndent);
      out.writeln('$branchIndent${_pfx}Pos++;');
      final target = edge.to!;
      if (sccs.sccOfState[target] == sccId) {
        if (target != sId) {
          out.writeln('${branchIndent}state = $target;');
        }
      } else {
        for (final stmt in callDownstream(target).split('; ')) {
          final trimmed = stmt.endsWith(';') ? stmt : '$stmt;';
          out.writeln('$branchIndent$trimmed');
        }
      }
    }

    final fullDomainCovered = kleene == null
        ? (remEdges.length == 1 &&
              remEdges[0].ranges.length == 1 &&
              remEdges[0].ranges[0] == (0, 0xFFFF))
        : (remEdges.length == 1 &&
              _coversComplement(remEdges[0].ranges, kleene.ranges));
    if (fullDomainCovered) {
      emitOutcome(remEdges[0], indent);
      return;
    }

    _sfNeedsSrcField = true;
    out.writeln('${indent}final c = $srcExpr.codeUnitAt(${_pfx}Pos);');
    _emitRelationalSwitchOrBst(
      out,
      cVar: 'c',
      edges: remEdges,
      excludedKleene: kleene,
      emitOutcome: emitOutcome,
      indent: indent,
    );
  }

  // -------------------------------------------------------------------------
  // Start-State Selector, Tag Ops, `recordAccept` & Match Resolution Helpers
  // -------------------------------------------------------------------------

  void _emitStartStateInit(
    StringBuffer out, {
    required String srcExpr,
    required String startVar,
    required String stateVar,
    required Set<String> usedLocals,
    required String indent,
  }) {
    final sSoi = analysis.sSoi;
    final sLt = analysis.sLt;
    final sWord = analysis.sWord;
    final effUnicodeIcWord = analysis.effUnicodeIcWord;
    final effLead = analysis.effLead;
    final sOther = analysis.sOther;

    if (sSoi == sOther &&
        sLt == sOther &&
        sWord == sOther &&
        effUnicodeIcWord == sOther &&
        effLead == sOther) {
      out.writeln('${indent}var $stateVar = $sSoi;');
      return;
    }
    if (sLt == sOther &&
        sWord == sOther &&
        effUnicodeIcWord == sOther &&
        effLead == sOther) {
      out.writeln('${indent}var $stateVar = $startVar == 0 ? $sSoi : $sOther;');
      return;
    }

    final prevVar = freshLocalName('prev', Set<String>.of(usedLocals));
    final initState = sSoi == sOther ? sOther : sSoi;
    out.writeln('${indent}var $stateVar = $initState;');
    out.writeln('${indent}if ($startVar > 0) {');
    out.writeln(
      '$indent  final $prevVar = $srcExpr.codeUnitAt($startVar - 1);',
    );

    final branches = <(String, int)>[];
    if (sLt != sOther) {
      branches.add((
        '$prevVar == 0x0A || $prevVar == 0x0D || '
            '$prevVar == 0x2028 || $prevVar == 0x2029',
        sLt,
      ));
    }
    final asciiWordCond =
        '($prevVar >= 0x30 && $prevVar <= 0x39) || '
        '($prevVar >= 0x41 && $prevVar <= 0x5A) || '
        '$prevVar == 0x5F || '
        '($prevVar >= 0x61 && $prevVar <= 0x7A)';
    final iuWordCond = '$prevVar == 0x017F || $prevVar == 0x212A';
    if (effUnicodeIcWord == sWord) {
      if (sWord != sOther) {
        branches.add(('$asciiWordCond || $iuWordCond', sWord));
      }
    } else {
      if (sWord != sOther) {
        branches.add((asciiWordCond, sWord));
      }
      if (effUnicodeIcWord != sOther) {
        branches.add((iuWordCond, effUnicodeIcWord));
      }
    }
    if (ir.unicode && effLead != sOther) {
      branches.add(('($prevVar & 0xFC00) == 0xD800', effLead));
    }

    for (var i = 0; i < branches.length; i++) {
      final kw = i == 0 ? 'if' : '} else if';
      out.writeln('$indent  $kw (${branches[i].$1}) {');
      out.writeln('$indent    $stateVar = ${branches[i].$2};');
    }
    if (sSoi != sOther) {
      out.writeln('$indent  } else {');
      out.writeln('$indent    $stateVar = $sOther;');
    }
    out.writeln('$indent  }');
    out.writeln('$indent}');
  }

  void _emitTagOpsInline(
    StringBuffer out,
    int effCmdId,
    _InlineEmitContext ctx, {
    required String indent,
  }) {
    if (effCmdId == 0) return;
    for (final op in analysis.filteredCmdOps[effCmdId]) {
      final dst = ctx.workRegVars[op.dst]!;
      switch (op.op) {
        case IrTagOpKind.setPos:
          out.writeln('$indent$dst = ${ctx.posVar};');
        case IrTagOpKind.setNeg:
          out.writeln('$indent$dst = -1;');
        case IrTagOpKind.copy:
          out.writeln('$indent$dst = ${ctx.workRegVars[op.src!]!};');
      }
    }
  }

  void _emitRecordAcceptInline(
    StringBuffer out, {
    required int ruleId,
    required int rawTagCmd,
    required _InlineEmitContext ctx,
    required String indent,
  }) {
    _emitRecordAcceptFromEffCmdInline(
      out,
      ruleId: ruleId,
      effTagCmd: analysis.effCmd(rawTagCmd),
      ctx: ctx,
      indent: indent,
    );
  }

  void _emitRecordAcceptFromEffCmdInline(
    StringBuffer out, {
    required int ruleId,
    required int effTagCmd,
    required _InlineEmitContext ctx,
    required String indent,
  }) {
    _emitTagOpsInline(out, effTagCmd, ctx, indent: indent);
    if (!analysis.useEffectiveEnd) {
      out.writeln('$indent${ctx.matchedRuleVar} = $ruleId;');
      if (analysis.needsMarkerVar) {
        out.writeln('$indent${ctx.markerVar} = ${ctx.posVar};');
      }
      return;
    }

    final meReg = ir.rules[ruleId].matchEndReg;
    final String candExpr;
    if (meReg == null) {
      candExpr = ctx.posVar;
    } else {
      ctx.usedCandEndVar = true;
      final meVar = ctx.workRegVars[meReg]!;
      out.writeln(
        '$indent${ctx.candEndVar} = $meVar >= 0 ? $meVar : ${ctx.posVar};',
      );
      candExpr = ctx.candEndVar;
    }

    out.writeln(
      '${indent}if (${ctx.matchedRuleVar} < 0 || '
      '$candExpr > ${ctx.markerVar} || '
      '($candExpr == ${ctx.markerVar} && $ruleId <= ${ctx.matchedRuleVar})) {',
    );
    out.writeln('$indent  ${ctx.matchedRuleVar} = $ruleId;');
    out.writeln('$indent  ${ctx.markerVar} = $candExpr;');
    for (final k in analysis.neededBestRegs) {
      out.writeln(
        '$indent  ${ctx.bestRegVars[k]!} = ${ctx.workRegVars[k]!};',
      );
    }
    out.writeln('$indent}');
  }

  void _emitTagOpsFields(
    StringBuffer out,
    int effCmdId, {
    required String indent,
  }) {
    if (effCmdId == 0) return;
    for (final op in analysis.filteredCmdOps[effCmdId]) {
      switch (op.op) {
        case IrTagOpKind.setPos:
          out.writeln('$indent${_pfx}R${op.dst} = ${_pfx}Pos;');
        case IrTagOpKind.setNeg:
          out.writeln('$indent${_pfx}R${op.dst} = -1;');
        case IrTagOpKind.copy:
          out.writeln('$indent${_pfx}R${op.dst} = ${_pfx}R${op.src!};');
      }
    }
  }

  void _emitRecordAcceptFields(
    StringBuffer out, {
    required int ruleId,
    required int rawTagCmd,
    required String indent,
  }) {
    _emitRecordAcceptFromEffCmdFields(
      out,
      ruleId: ruleId,
      effTagCmd: analysis.effCmd(rawTagCmd),
      indent: indent,
    );
  }

  void _emitRecordAcceptFromEffCmdFields(
    StringBuffer out, {
    required int ruleId,
    required int effTagCmd,
    required String indent,
  }) {
    _emitTagOpsFields(out, effTagCmd, indent: indent);
    if (!analysis.useEffectiveEnd) {
      out.writeln('$indent${_pfx}MatchedRule = $ruleId;');
      if (analysis.needsMarkerVar) {
        out.writeln('$indent${_pfx}Marker = ${_pfx}Pos;');
      }
      return;
    }

    final meReg = ir.rules[ruleId].matchEndReg;
    final String candExpr;
    if (meReg == null) {
      candExpr = '${_pfx}Pos';
    } else {
      _sfNeedsCandEndField = true;
      out.writeln(
        '$indent${_pfx}CandEnd = ${_pfx}R$meReg >= 0 ? ${_pfx}R$meReg : ${_pfx}Pos;',
      );
      candExpr = '${_pfx}CandEnd';
    }

    out.writeln(
      '${indent}if (${_pfx}MatchedRule < 0 || '
      '$candExpr > ${_pfx}Marker || '
      '($candExpr == ${_pfx}Marker && $ruleId <= ${_pfx}MatchedRule)) {',
    );
    out.writeln('$indent  ${_pfx}MatchedRule = $ruleId;');
    out.writeln('$indent  ${_pfx}Marker = $candExpr;');
    for (final k in analysis.neededBestRegs) {
      out.writeln('$indent  ${_pfx}BestR$k = ${_pfx}R$k;');
    }
    out.writeln('$indent}');
  }

  void _emitBoundRuleSwitch(
    StringBuffer out, {
    required ScannerBindingSpec bind,
    required String srcExpr,
    required String startVar,
    required String matchedRuleVar,
    required String endPosVar,
    required String fallbackEndVar,
    required Map<int, String> winRegs,
    required Set<String> usedLocals,
    required String indent,
  }) {
    // Compute `endPos` before dispatching rule action (handles `!useEffectiveEnd`
    // rules with `matchEndReg != null`, e.g. under `MatchPolicy.leftmostFirst`).
    final nonEffLookaheadRules = <IrRule>[
      if (!analysis.useEffectiveEnd)
        for (final r in ir.rules)
          if (r.matchEndReg != null) r,
    ];
    if (nonEffLookaheadRules.isEmpty) {
      out.writeln('${indent}final $endPosVar = $fallbackEndVar;');
    } else {
      out.writeln('${indent}final $endPosVar = switch ($matchedRuleVar) {');
      for (final r in nonEffLookaheadRules) {
        final meVar = winRegs[r.matchEndReg!]!;
        out.writeln(
          '$indent  ${r.id} => $meVar >= 0 ? $meVar : $fallbackEndVar,',
        );
      }
      out.writeln('$indent  _ => $fallbackEndVar,');
      out.writeln('$indent};');
    }

    out.writeln('${indent}position = $endPosVar;');
    out.writeln('${indent}setMatchRange($startVar, $endPosVar);');
    out.writeln('${indent}switch ($matchedRuleVar) {');
    for (var i = 0; i < bind.rules.length; i++) {
      final ruleBind = bind.rules[i];
      final irRule = ir.rules[i];
      out.writeln('$indent  case $i:');
      final argExprs = <String>[];
      for (final param in ruleBind.params) {
        final cap = irRule.captures.firstWhere(
          (c) => c.group == param.captureGroup,
        );
        argExprs.add(
          formatRegCaptureArg(
            param: param,
            srcExpr: srcExpr,
            startExpr: winRegs[cap.startReg]!,
            endExpr: winRegs[cap.endReg]!,
          ),
        );
      }
      emitRuleActionDispatch(
        out,
        rule: ruleBind,
        argExprs: argExprs,
        usedLocals: Set<String>.of(usedLocals),
        indent: '$indent    ',
        tokenType: bind.tokenType,
      );
    }
    out.writeln('$indent}');
  }

  void _emitStandaloneReturnMatch(
    StringBuffer out, {
    required String matchedRuleVar,
    required String endPosVar,
    required String fallbackEndVar,
    required Map<int, String> winRegs,
    required String indent,
  }) {
    final nonEffLookaheadRules = <IrRule>[
      if (!analysis.useEffectiveEnd)
        for (final r in ir.rules)
          if (r.matchEndReg != null) r,
    ];
    final String finalEndExpr;
    if (nonEffLookaheadRules.isEmpty) {
      finalEndExpr = fallbackEndVar;
    } else {
      out.writeln('${indent}final $endPosVar = switch ($matchedRuleVar) {');
      for (final r in nonEffLookaheadRules) {
        final meVar = winRegs[r.matchEndReg!]!;
        out.writeln(
          '$indent  ${r.id} => $meVar >= 0 ? $meVar : $fallbackEndVar,',
        );
      }
      out.writeln('$indent  _ => $fallbackEndVar,');
      out.writeln('$indent};');
      finalEndExpr = endPosVar;
    }

    final rulesWithCaptures = <IrRule>[
      for (final r in ir.rules)
        if (r.captures.isNotEmpty) r,
    ];
    if (rulesWithCaptures.isEmpty) {
      out.writeln('${indent}return (');
      out.writeln('$indent  ruleId: $matchedRuleVar,');
      out.writeln('$indent  start: start,');
      out.writeln('$indent  end: $finalEndExpr,');
      out.writeln('$indent  captures: const <(int, int)?>[],');
      out.writeln('$indent);');
      return;
    }

    out.writeln('${indent}final captures = switch ($matchedRuleVar) {');
    for (final r in rulesWithCaptures) {
      out.writeln('$indent  ${r.id} => <(int, int)?>[');
      for (final cap in r.captures) {
        final s = winRegs[cap.startReg]!;
        final e = winRegs[cap.endReg]!;
        out.writeln('$indent    $s >= 0 && $e >= 0 ? ($s, $e) : null,');
      }
      out.writeln('$indent  ],');
    }
    out.writeln('$indent  _ => const <(int, int)?>[],');
    out.writeln('$indent};');
    out.writeln('${indent}return (');
    out.writeln('$indent  ruleId: $matchedRuleVar,');
    out.writeln('$indent  start: start,');
    out.writeln('$indent  end: $finalEndExpr,');
    out.writeln('$indent  captures: captures,');
    out.writeln('$indent);');
  }

  // -------------------------------------------------------------------------
  // Dispatch Emission Helpers (Relational Switch, BST, Dense Class Switch)
  // -------------------------------------------------------------------------

  void _emitRelationalSwitchOrBst(
    StringBuffer out, {
    required String cVar,
    required List<_CoalescedEdge> edges,
    required _CoalescedEdge? excludedKleene,
    required void Function(_CoalescedEdge?, String) emitOutcome,
    required String indent,
  }) {
    // Compute dead-transition intervals over `[0, 0xFFFF] \ excludedKleene`.
    final covered = <(int, int)>[
      if (excludedKleene != null) ...excludedKleene.ranges,
      for (final e in edges) ...e.ranges,
    ]..sort((a, b) => a.$1.compareTo(b.$1));
    final deadIntervals = _complementInclusive16(
      _mergeInclusiveIntervals(covered),
    );

    // Pick outcome (an edge or `null` dead exit) with the most intervals as
    // `default:` to fold complements (`[^a]`, `\P{L}`) into tiny switches.
    _CoalescedEdge? defaultEdge;
    var defaultIntervalCount = deadIntervals.length;
    for (final e in edges) {
      if (e.ranges.length > defaultIntervalCount) {
        defaultEdge = e;
        defaultIntervalCount = e.ranges.length;
      }
    }

    var nonDefaultIntervalCount = defaultEdge == null
        ? 0
        : deadIntervals.length;
    for (final e in edges) {
      if (!identical(e, defaultEdge)) {
        nonDefaultIntervalCount += e.ranges.length;
      }
    }

    if (nonDefaultIntervalCount > _maxRelationalSwitchIntervals) {
      final spans = _buildCharSpans(edges, excludeEdge: excludedKleene);
      _emitBst(
        out,
        cVar: cVar,
        spans: spans,
        loIdx: 0,
        hiIdx: spans.length - 1,
        emitOutcome: emitOutcome,
        indent: indent,
      );
      return;
    }

    out.writeln('${indent}switch ($cVar) {');
    for (final e in edges) {
      if (identical(e, defaultEdge)) continue;
      final pat = e.ranges.map(_formatRelationalPattern).join(' || ');
      out.writeln('$indent  case $pat:');
      emitOutcome(e, '$indent    ');
    }
    if (defaultEdge != null && deadIntervals.isNotEmpty) {
      final deadPat = deadIntervals.map(_formatRelationalPattern).join(' || ');
      out.writeln('$indent  case $deadPat:');
      emitOutcome(null, '$indent    ');
    }
    out.writeln('$indent  default:');
    emitOutcome(defaultEdge, '$indent    ');
    out.writeln('$indent}');
  }

  List<_CharSpan> _buildCharSpans(
    List<_CoalescedEdge> edges, {
    required _CoalescedEdge? excludeEdge,
  }) {
    final raw = <_CharSpan>[
      for (final e in edges)
        if (!identical(e, excludeEdge))
          for (final (lo, hi) in e.ranges) _CharSpan(lo, hi, e),
    ]..sort((a, b) => a.lo.compareTo(b.lo));

    final excluded = excludeEdge?.ranges ?? const <(int, int)>[];
    var exIdx = 0;

    // Fill dead gaps (`edge == null`) outside `excluded`.
    final all = <_CharSpan>[];
    void addGap(int from, int to) {
      var cur = from;
      while (cur <= to) {
        while (exIdx < excluded.length && excluded[exIdx].$2 < cur) {
          exIdx++;
        }
        if (exIdx >= excluded.length || excluded[exIdx].$1 > to) {
          all.add(_CharSpan(cur, to, null));
          return;
        }
        final (exLo, exHi) = excluded[exIdx];
        if (exLo > cur) {
          all.add(_CharSpan(cur, exLo - 1, null));
        }
        cur = exHi + 1;
      }
    }

    var cursor = 0;
    for (final sp in raw) {
      if (sp.lo > cursor) {
        addGap(cursor, sp.lo - 1);
      }
      all.add(sp);
      cursor = sp.hi + 1;
    }
    if (cursor <= 0xFFFF) {
      addGap(cursor, 0xFFFF);
    }

    // Merge adjacent spans sharing identical `edge`.
    if (all.isEmpty) {
      return <_CharSpan>[const _CharSpan(0, 0xFFFF, null)];
    }
    final merged = <_CharSpan>[all[0]];
    for (var i = 1; i < all.length; i++) {
      final prev = merged.last;
      final cur = all[i];
      if (identical(prev.edge, cur.edge)) {
        merged[merged.length - 1] = _CharSpan(prev.lo, cur.hi, prev.edge);
      } else {
        merged.add(cur);
      }
    }
    return merged;
  }

  void _emitBst(
    StringBuffer out, {
    required String cVar,
    required List<_CharSpan> spans,
    required int loIdx,
    required int hiIdx,
    required void Function(_CoalescedEdge?, String) emitOutcome,
    required String indent,
  }) {
    if (loIdx == hiIdx) {
      emitOutcome(spans[loIdx].edge, indent);
      return;
    }
    if (loIdx + 1 == hiIdx) {
      out.writeln('${indent}if ($cVar < ${_hex(spans[hiIdx].lo)}) {');
      emitOutcome(spans[loIdx].edge, '$indent  ');
      out.writeln('$indent} else {');
      emitOutcome(spans[hiIdx].edge, '$indent  ');
      out.writeln('$indent}');
      return;
    }
    // Sandwich optimization: `[outer, mid, outer]` -> single range check!
    if (loIdx + 2 == hiIdx && identical(spans[loIdx].edge, spans[hiIdx].edge)) {
      final midSpan = spans[loIdx + 1];
      final cond = _formatSingleRangeCond(cVar, midSpan.lo, midSpan.hi);
      out.writeln('${indent}if ($cond) {');
      emitOutcome(midSpan.edge, '$indent  ');
      out.writeln('$indent} else {');
      emitOutcome(spans[loIdx].edge, '$indent  ');
      out.writeln('$indent}');
      return;
    }

    // Weighted midpoint split (`ASCII * 10000 + non-ASCII`).
    var totalWeight = 0;
    for (var i = loIdx; i <= hiIdx; i++) {
      totalWeight += spans[i].weight;
    }
    var bestSplit = loIdx + 1;
    var bestDiff = totalWeight;
    var leftSum = 0;
    for (var split = loIdx + 1; split <= hiIdx; split++) {
      leftSum += spans[split - 1].weight;
      final rightSum = totalWeight - leftSum;
      final diff = (leftSum - rightSum).abs();
      if (diff < bestDiff) {
        bestDiff = diff;
        bestSplit = split;
      }
    }

    out.writeln('${indent}if ($cVar < ${_hex(spans[bestSplit].lo)}) {');
    _emitBst(
      out,
      cVar: cVar,
      spans: spans,
      loIdx: loIdx,
      hiIdx: bestSplit - 1,
      emitOutcome: emitOutcome,
      indent: '$indent  ',
    );
    out.writeln('$indent} else {');
    _emitBst(
      out,
      cVar: cVar,
      spans: spans,
      loIdx: bestSplit,
      hiIdx: hiIdx,
      emitOutcome: emitOutcome,
      indent: '$indent  ',
    );
    out.writeln('$indent}');
  }

  void _emitDenseClassSwitch(
    StringBuffer out, {
    required String ecVar,
    required List<_CoalescedEdge> edges,
    required _CoalescedEdge? excludedKleene,
    required void Function(_CoalescedEdge?, String) emitOutcome,
    required String indent,
  }) {
    final k = ir.alphabet.classCount;
    final usedClass = Uint8List(k);
    if (excludedKleene != null) {
      for (final cId in excludedKleene.classIds) {
        usedClass[cId] = 1;
      }
    }
    for (final e in edges) {
      for (final cId in e.classIds) {
        usedClass[cId] = 1;
      }
    }
    final deadClasses = <int>[
      for (var cId = 1; cId < k; cId++)
        if (usedClass[cId] == 0) cId,
    ];

    _CoalescedEdge? defaultEdge;
    var defaultClassCount = deadClasses.length;
    for (final e in edges) {
      if (e.classIds.length > defaultClassCount) {
        defaultEdge = e;
        defaultClassCount = e.classIds.length;
      }
    }

    out.writeln('${indent}switch ($ecVar) {');
    for (final e in edges) {
      if (identical(e, defaultEdge)) continue;
      out.writeln('$indent  case ${_formatClassPattern(e.classIds)}:');
      emitOutcome(e, '$indent    ');
    }
    if (defaultEdge != null && deadClasses.isNotEmpty) {
      out.writeln('$indent  case ${_formatClassPattern(deadClasses)}:');
      emitOutcome(null, '$indent    ');
    }
    out.writeln('$indent  default:');
    emitOutcome(defaultEdge, '$indent    ');
    out.writeln('$indent}');
  }

  String _buildClassNotInCond(String ecVar, List<int> selfClasses) {
    final k = ir.alphabet.classCount;
    final inSelf = Uint8List(k);
    for (final cId in selfClasses) {
      inSelf[cId] = 1;
    }
    final comp = <int>[
      for (var cId = 1; cId < k; cId++)
        if (inSelf[cId] == 0) cId,
    ];
    if (comp.isEmpty) {
      return 'false';
    }
    if (comp.length <= selfClasses.length) {
      return _formatClassBoolOr(ecVar, comp);
    }
    if (selfClasses.length == 1) {
      return '$ecVar != ${selfClasses[0]}';
    }
    return '!(${_formatClassBoolOr(ecVar, selfClasses)})';
  }
}

// ---------------------------------------------------------------------------
// Pure Formatting Helpers (Zero Unnecessary Parentheses!)
// ---------------------------------------------------------------------------

final class _InlineEmitContext {
  _InlineEmitContext({
    required this.srcExpr,
    required this.startVar,
    required this.endVar,
    required this.posVar,
    required this.matchedRuleVar,
    required this.markerVar,
    required this.stateVar,
    required this.loopLabel,
    required this.workRegVars,
    required this.bestRegVars,
    required this.usedLocals,
    bool reserveClassifierLocals = false,
  }) : candEndVar = freshLocalName('candEnd', usedLocals),
       asciiEcVar = reserveClassifierLocals
           ? freshLocalName('asciiEc', usedLocals)
           : '',
       bmpHighVar = reserveClassifierLocals
           ? freshLocalName('bmpHigh', usedLocals)
           : '',
       bmpLowVar = reserveClassifierLocals
           ? freshLocalName('bmpLow', usedLocals)
           : '';

  final String srcExpr;
  final String startVar;
  final String endVar;
  final String posVar;
  final String matchedRuleVar;
  final String markerVar;
  final String stateVar;
  final String loopLabel;
  final String candEndVar;
  final String asciiEcVar;
  final String bmpHighVar;
  final String bmpLowVar;
  final Map<int, String> workRegVars;
  final Map<int, String> bestRegVars;
  final Set<String> usedLocals;

  bool usedLoopLabel = false;
  bool usedEndVar = false;
  bool usedCandEndVar = false;
}

bool _coversComplement(List<(int, int)> a, List<(int, int)> b) {
  final combined = _mergeInclusiveIntervals(
    <(int, int)>[...a, ...b]..sort((x, y) => x.$1.compareTo(y.$1)),
  );
  return combined.length == 1 && combined[0] == (0, 0xFFFF);
}

String _hex(int u) =>
    '0x${u.toRadixString(16).toUpperCase().padLeft(u <= 0xFF ? 2 : 4, '0')}';

String _formatRelationalPattern((int, int) r) {
  final (lo, hi) = r;
  if (lo == hi) return _hex(lo);
  if (lo == 0) return '<= ${_hex(hi)}';
  if (hi == 0xFFFF) return '>= ${_hex(lo)}';
  return '>= ${_hex(lo)} && <= ${_hex(hi)}';
}

String _formatSingleRangeCond(String cVar, int lo, int hi) {
  if (lo == hi) return '$cVar == ${_hex(lo)}';
  if (lo == 0) return '$cVar <= ${_hex(hi)}';
  if (hi == 0xFFFF) return '$cVar >= ${_hex(lo)}';
  return '$cVar >= ${_hex(lo)} && $cVar <= ${_hex(hi)}';
}

String _buildRangeBreakCond(String cVar, List<(int, int)> selfRanges) {
  final comp = _complementInclusive16(selfRanges);
  if (comp.length < selfRanges.length) {
    return _formatRangesOrCond(cVar, comp);
  }
  if (selfRanges.length == 1) {
    final (lo, hi) = selfRanges[0];
    if (lo == hi) return '$cVar != ${_hex(lo)}';
    if (lo == 0) return '$cVar > ${_hex(hi)}';
    if (hi == 0xFFFF) return '$cVar < ${_hex(lo)}';
    return '$cVar < ${_hex(lo)} || $cVar > ${_hex(hi)}';
  }
  return '!(${_formatRangesOrCond(cVar, selfRanges)})';
}

String _formatRangesOrCond(String cVar, List<(int, int)> ranges) {
  if (ranges.length == 1) {
    return _formatSingleRangeCond(cVar, ranges[0].$1, ranges[0].$2);
  }
  final parts = <String>[];
  for (final (lo, hi) in ranges) {
    if (lo == hi) {
      parts.add('$cVar == ${_hex(lo)}');
    } else if (lo == 0) {
      parts.add('$cVar <= ${_hex(hi)}');
    } else if (hi == 0xFFFF) {
      parts.add('$cVar >= ${_hex(lo)}');
    } else {
      parts.add('($cVar >= ${_hex(lo)} && $cVar <= ${_hex(hi)})');
    }
  }
  return parts.join(' || ');
}

String _formatClassPattern(List<int> sortedClassIds) {
  final parts = <String>[];
  var i = 0;
  while (i < sortedClassIds.length) {
    final start = sortedClassIds[i];
    var end = start;
    while (i + 1 < sortedClassIds.length && sortedClassIds[i + 1] == end + 1) {
      i++;
      end = sortedClassIds[i];
    }
    if (end - start >= 2) {
      parts.add('>= $start && <= $end');
    } else if (end == start + 1) {
      parts
        ..add('$start')
        ..add('$end');
    } else {
      parts.add('$start');
    }
    i++;
  }
  return parts.join(' || ');
}

String _formatClassBoolOr(String ecVar, List<int> sortedClassIds) {
  final runs = <(int, int)>[];
  var i = 0;
  while (i < sortedClassIds.length) {
    final start = sortedClassIds[i];
    var end = start;
    while (i + 1 < sortedClassIds.length && sortedClassIds[i + 1] == end + 1) {
      i++;
      end = sortedClassIds[i];
    }
    runs.add((start, end));
    i++;
  }
  if (runs.length == 1) {
    final (lo, hi) = runs[0];
    return lo == hi ? '$ecVar == $lo' : '$ecVar >= $lo && $ecVar <= $hi';
  }
  final parts = <String>[];
  for (final (lo, hi) in runs) {
    if (lo == hi) {
      parts.add('$ecVar == $lo');
    } else if (hi == lo + 1) {
      parts
        ..add('$ecVar == $lo')
        ..add('$ecVar == $hi');
    } else {
      parts.add('($ecVar >= $lo && $ecVar <= $hi)');
    }
  }
  return parts.join(' || ');
}
