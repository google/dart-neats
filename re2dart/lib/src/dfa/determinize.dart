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
import 'ir.dart';
import 'tnfa.dart';

// ---------------------------------------------------------------------------
// Mutable LA-TDFA Data Model (Consumed by M3b fallback / minimize / regalloc)
// ---------------------------------------------------------------------------

/// Capture group register mapping within a [TdfaRule].
final class TdfaCapture {
  /// Creates a mutable capture register mapping.
  TdfaCapture({
    required this.group,
    required this.name,
    required this.startReg,
    required this.endReg,
  });

  /// 1-based capture group index.
  final int group;

  /// Optional capture group name (`null` for unnamed groups).
  final String? name;

  /// Register index holding capture start UTF-16 offset (`-1` if unmatched).
  int startReg;

  /// Register index holding capture end UTF-16 offset (`-1` if unmatched).
  int endReg;

  /// Converts this capture mapping into an immutable [IrCapture].
  IrCapture toIrCapture() => IrCapture(
    group: group,
    name: name,
    startReg: startReg,
    endReg: endReg,
  );

  @override
  String toString() =>
      'TdfaCapture(group: $group, name: $name, '
      'startReg: $startReg, endReg: $endReg)';
}

/// Rule metadata within a [Tdfa].
final class TdfaRule {
  /// Creates a mutable TDFA rule entry.
  TdfaRule({
    required this.id,
    required this.name,
    this.matchEndReg,
    required this.captures,
  });

  /// 0-based rule index matching its position in [Tdfa.rules].
  final int id;

  /// Rule identifier.
  final String name;

  /// Optional register holding `@matchEnd` for trailing lookahead `r1(?=r2)`.
  int? matchEndReg;

  /// Capture group register mappings sorted ascending `1..N`.
  final List<TdfaCapture> captures;

  /// All output registers read when this rule wins (capture start/end +
  /// optional [matchEndReg]). Valid both before and after Pass 8 register
  /// allocation.
  List<int> get outputRegisters => <int>[
    for (final c in captures) ...<int>[c.startReg, c.endReg],
    ?matchEndReg,
  ];

  /// Converts this rule metadata into an immutable [IrRule].
  IrRule toIrRule() => IrRule(
    id: id,
    name: name,
    matchEndReg: matchEndReg,
    captures: <IrCapture>[for (final c in captures) c.toIrCapture()],
  );

  @override
  String toString() =>
      'TdfaRule(id: $id, name: $name, matchEndReg: $matchEndReg, '
      'captures: $captures)';
}

/// Entry state IDs for the mutually exclusive 1-unit lookbehind contexts.
final class TdfaStartStates {
  /// Creates explicit start state bindings for all lookbehind contexts.
  TdfaStartStates({
    required this.startOfInput,
    required this.afterLineTerminator,
    required this.afterWord,
    int? afterUnicodeIgnoreCaseWord,
    required this.afterLeadSurrogate,
    required this.afterNonWord,
  }) : afterUnicodeIgnoreCaseWord = afterUnicodeIgnoreCaseWord ?? afterWord;

  /// Convenience constructor when all lookbehind contexts share [stateId].
  TdfaStartStates.uniform(int stateId)
    : startOfInput = stateId,
      afterLineTerminator = stateId,
      afterWord = stateId,
      afterUnicodeIgnoreCaseWord = stateId,
      afterLeadSurrogate = stateId,
      afterNonWord = stateId;

  /// Start state for `start == 0`.
  int startOfInput;

  /// Start state when `input[start - 1]` is an ECMA-262 `LineTerminator`.
  int afterLineTerminator;

  /// Start state when `input[start - 1]` is an ASCII word code unit
  /// (`[0-9A-Za-z_]`).
  int afterWord;

  /// Start state when `unicode == true`, `unicodeIgnoreCaseWordBoundary == true`,
  /// and `input[start - 1]` is `U+017F` (`ſ`) or `U+212A` (`K`).
  int afterUnicodeIgnoreCaseWord;

  /// Start state when `unicode == true` and `input[start - 1]` is a lead
  /// surrogate `0xD800..0xDBFF`.
  int afterLeadSurrogate;

  /// Default start state for all other preceding code units.
  int afterNonWord;

  /// All distinct-context start state IDs in canonical order (`afterUnicodeIgnoreCaseWord`
  /// included when distinct from [afterWord]).
  List<int> get values => <int>[
    startOfInput,
    afterLineTerminator,
    afterWord,
    if (afterUnicodeIgnoreCaseWord != afterWord) afterUnicodeIgnoreCaseWord,
    afterLeadSurrogate,
    afterNonWord,
  ];

  /// Converts these start states into an immutable [IrStartStates].
  IrStartStates toIrStartStates() => IrStartStates(
    startOfInput: startOfInput,
    afterLineTerminator: afterLineTerminator,
    afterWord: afterWord,
    afterUnicodeIgnoreCaseWord: afterUnicodeIgnoreCaseWord,
    afterLeadSurrogate: afterLeadSurrogate,
    afterNonWord: afterNonWord,
  );

  @override
  String toString() =>
      'TdfaStartStates(startOfInput: $startOfInput, '
      'afterLineTerminator: $afterLineTerminator, '
      'afterWord: $afterWord, '
      '${afterUnicodeIgnoreCaseWord != afterWord ? "afterUnicodeIgnoreCaseWord: $afterUnicodeIgnoreCaseWord, " : ""}'
      'afterLeadSurrogate: $afterLeadSurrogate, '
      'afterNonWord: $afterNonWord)';
}

/// Outgoing transition from a [TdfaState] on equivalence class [classId].
final class TdfaTransition {
  /// Creates a mutable TDFA transition.
  TdfaTransition({
    required this.classId,
    required this.to,
    this.tagCmd = 0,
    this.lookaheadAcceptRule,
    this.lookaheadTagCmd = 0,
  });

  /// Input equivalence class ID (`1..alphabet.classCount - 1`).
  final int classId;

  /// Target state ID, or `null` for a dead lookahead-only arc.
  int? to;

  /// Consuming tag-command pool index executed at `pos` before advancing.
  int tagCmd;

  /// Optional pre-step zero-width lookahead accept rule ID (executed BEFORE
  /// [tagCmd] and before advancing `pos`).
  int? lookaheadAcceptRule;

  /// Tag-command pool index executed on [lookaheadAcceptRule] acceptance.
  int lookaheadTagCmd;

  /// Converts this transition into an immutable [IrTransition].
  IrTransition toIrTransition() => IrTransition(
    classId: classId,
    to: to,
    tagCmd: tagCmd,
    lookaheadAcceptRule: lookaheadAcceptRule,
    lookaheadTagCmd: lookaheadTagCmd,
  );

  @override
  String toString() =>
      'TdfaTransition(classId: $classId, to: $to, tagCmd: $tagCmd, '
      'lookaheadAcceptRule: $lookaheadAcceptRule, '
      'lookaheadTagCmd: $lookaheadTagCmd)';
}

/// Single state in a mutable [Tdfa] transformed across M3a -> M3b.
final class TdfaState {
  /// Creates a mutable TDFA state.
  TdfaState({
    required this.id,
    this.acceptRule,
    this.finalTagCmd = 0,
    this.eofAcceptRule,
    this.eofTagCmd = 0,
    this.saveMarker = false,
    List<TdfaTransition>? transitions,
  }) : transitions = transitions ?? <TdfaTransition>[];

  /// 0-based state ID matching its index in [Tdfa.states].
  int id;

  /// Unconditional state-level accept rule ID, or `null`.
  int? acceptRule;

  /// Tag-command pool index executed on [acceptRule] acceptance.
  int finalTagCmd;

  /// EOF accept rule ID when `pos == end`, or `null`.
  int? eofAcceptRule;

  /// Tag-command pool index executed on [eofAcceptRule] acceptance.
  int eofTagCmd;

  /// Whether entering this state snapshots acceptance + marker immediately.
  bool saveMarker;

  /// Sorted ascending by [TdfaTransition.classId], with unique class IDs and
  /// pure dead arcs (`to == null && lookaheadAcceptRule == null`) omitted.
  List<TdfaTransition> transitions;

  /// Binary-search lookup of the outgoing transition for [classId], or `null`
  /// if dead.
  TdfaTransition? transitionFor(int classId) {
    var lo = 0;
    var hi = transitions.length - 1;
    while (lo <= hi) {
      final mid = (lo + hi) >>> 1;
      final t = transitions[mid];
      if (classId < t.classId) {
        hi = mid - 1;
      } else if (classId > t.classId) {
        lo = mid + 1;
      } else {
        return t;
      }
    }
    return null;
  }

  @override
  String toString() =>
      'TdfaState(id: $id, acceptRule: $acceptRule, finalTagCmd: $finalTagCmd, '
      'eofAcceptRule: $eofAcceptRule, eofTagCmd: $eofTagCmd, '
      'saveMarker: $saveMarker, transitions: ${transitions.length})';
}

/// Lookahead Tagged DFA produced by [determinizeTnfa] and refined by M3b
/// (`fallback.dart`, `minimize.dart`, `regalloc.dart`).
final class Tdfa {
  /// Creates a mutable [Tdfa].
  Tdfa({
    required this.unicode,
    required this.unicodeIgnoreCaseWordBoundary,
    required this.matchPolicy,
    required this.alphabet,
    required this.rules,
    required this.startStates,
    required this.registerCount,
    required this.outputRegisterCount,
    required this.needsMarker,
    this.fallbackAnalyzed = false,
    this.fallthru,
    required this.tagCommands,
    required this.states,
  });

  /// Whether this automaton operates in Unicode (`unicode: true`) mode.
  final bool unicode;

  /// Whether any rule in this `unicode: true` scanner uses `/iu` word-boundary
  /// assertions (`\b`/`\B` with `caseSensitive: false`), requiring `start > 0`
  /// after `U+017F` (`ſ`) or `U+212A` (`K`) to route to
  /// [TdfaStartStates.afterUnicodeIgnoreCaseWord]. Always `false` when
  /// [unicode] is `false`.
  final bool unicodeIgnoreCaseWordBoundary;

  /// Match disambiguation policy (`longestMatch` or `leftmostFirst`).
  final MatchPolicy matchPolicy;

  /// UTF-16 equivalence-class partition (`eofClass = 0`, `1..K-1`).
  final AlphabetPartition alphabet;

  /// Rule metadata indexed `0..rules.length - 1`.
  final List<TdfaRule> rules;

  /// Entry states for the 5 1-unit lookbehind start contexts.
  TdfaStartStates startStates;

  /// Total number of scalar tag registers (`0..registerCount - 1`).
  int registerCount;

  /// Initial boundary `T` separating dedicated output registers `[0, T)` from
  /// non-negative working registers `[T, registerCount)` immediately after
  /// [determinizeTnfa]. After Pass 8 (`regalloc.dart`), query
  /// [TdfaRule.outputRegisters] directly.
  final int outputRegisterCount;

  /// Whether the runtime needs fallback marker tracking.
  bool needsMarker;

  /// `false` immediately after [determinizeTnfa]; set to `true` by Pass 6
  /// (`fallback.dart`).
  bool fallbackAnalyzed;

  /// Per-state fallthru bitmap computed by Pass 6 (`fallback.dart`), remapped
  /// by Pass 7 (`minimize.dart`), and consumed by Pass 8 (`regalloc.dart`).
  /// `null` before Pass 6.
  List<bool>? fallthru;

  /// Deduplicated tag-command pool (`tagCommands[0]` is always `[]`).
  List<List<IrTagOp>> tagCommands;

  /// TDFA states indexed `0..states.length - 1` (`states[i].id == i`).
  List<TdfaState> states;

  /// Converts this [Tdfa] into a canonical [ScannerIr] satisfying all
  /// `ScannerIr.validate()` invariants.
  ///
  /// When [fallbackAnalyzed] is `false` (pre-Pass 6), applies sound
  /// conservative `saveMarker` and `needsMarker` values without mutating
  /// `this`. When [fallbackAnalyzed] is `true`, emits the exact Pass-6 values.
  ScannerIr toScannerIr() {
    final bool effectiveNeedsMarker;
    if (fallbackAnalyzed) {
      effectiveNeedsMarker = needsMarker;
    } else {
      effectiveNeedsMarker = states.any(
        (s) =>
            (s.acceptRule != null && s.transitions.any((t) => t.to != null)) ||
            s.transitions.any(
              (t) => t.lookaheadAcceptRule != null && t.to != null,
            ),
      );
    }

    final irStates = <IrState>[
      for (final s in states)
        IrState(
          id: s.id,
          acceptRule: s.acceptRule,
          finalTagCmd: s.finalTagCmd,
          eofAcceptRule: s.eofAcceptRule,
          eofTagCmd: s.eofTagCmd,
          saveMarker: fallbackAnalyzed
              ? s.saveMarker
              : (s.acceptRule != null &&
                    s.transitions.any((t) => t.to != null)),
          transitions: <IrTransition>[
            for (final t in s.transitions) t.toIrTransition(),
          ],
        ),
    ];

    return ScannerIr(
      unicode: unicode,
      unicodeIgnoreCaseWordBoundary: unicode && unicodeIgnoreCaseWordBoundary,
      matchPolicy: matchPolicy,
      alphabet: alphabet.toIrAlphabet(),
      registerCount: registerCount,
      needsMarker: effectiveNeedsMarker,
      rules: <IrRule>[for (final r in rules) r.toIrRule()],
      startStates: startStates.toIrStartStates(),
      tagCommands: tagCommands,
      states: irStates,
    );
  }
}

// ---------------------------------------------------------------------------
// LA-TDFA Determinizer Entry Point & Internals
// ---------------------------------------------------------------------------

/// 1-unit lookbehind classification of the preceding UTF-16 code unit.
enum _PrevCharKind {
  other,
  lineTerminator,
  asciiWord,
  unicodeIcOnlyWord,
  leadSurrogate,
}

const int _kNilVer = -1;
const int _kOverwritten = -2;
const int _kTier1Rank = 0x3FFFFFFF;
const int _kNoTempBase = 0x3FFFFFFF;

const int _kNeedAtStart = 1 << 0;
const int _kNeedLineTerm = 1 << 1;
const int _kNeedAsciiOnlyWord = 1 << 2;
const int _kNeedUnicodeIcWord = 1 << 3;
const int _kNeedLeadSurr = 1 << 4;

final Int32List _emptyInt32List = Int32List(0);

/// Determinizes [tnfa] into a raw Lookahead Tagged DFA ([Tdfa]) enforcing
/// [matchPolicy], 5-context lookbehind projection, 3-site acceptance
/// promotion, disjoint output registers `[0, T)` vs. non-negative working
/// registers `[T, ∞)`, bijective `findState`, and cycle-breaking parallel copy
/// lowering.
///
/// Throws [RangeError] if [maxTdfaStates] `< 1`.
/// Throws [ScannerCompileException] if the TDFA exceeds [maxTdfaStates] states.
Tdfa determinizeTnfa(
  Tnfa tnfa, {
  required bool unicode,
  required MatchPolicy matchPolicy,
  int maxTdfaStates = 50000,
}) {
  if (maxTdfaStates < 1) {
    throw RangeError.value(maxTdfaStates, 'maxTdfaStates', 'must be >= 1');
  }
  return _Determinizer(
    tnfa,
    unicode: unicode,
    matchPolicy: matchPolicy,
    maxTdfaStates: maxTdfaStates,
  ).run();
}

final class _Seed {
  const _Seed(this.stateId, this.ruleId, this.tvers);

  final int stateId;
  final int ruleId;
  final Int32List tvers;
}

final class _DfsFrame {
  const _DfsFrame(
    this.stateId,
    this.ruleId,
    this.tvers,
    this.thistHead,
    this.hasMatchEndInThist,
  );

  final int stateId;
  final int ruleId;
  final Int32List tvers;
  final int thistHead;
  final bool hasMatchEndInThist;
}

final class _KernelItem {
  _KernelItem(this.tnfaState, this.ruleId, this.tvers, this.effThist);

  final int tnfaState;
  final int ruleId;
  Int32List tvers;
  final List<int> effThist;
}

final class _InternalState {
  _InternalState({
    required this.id,
    required this.atStart,
    required this.prevKind,
    required this.items,
    required this.regs,
    required this.matchEndRanks,
    required this.maxMatchEndRank,
    required this.hasBarrierAsserts,
  });

  final int id;
  final bool atStart;
  final _PrevCharKind prevKind;
  final List<_KernelItem> items;
  final Int32List regs;

  /// Compressed chronological total-preorder ranks (`0..D-1`) aligned 1-to-1
  /// with [regs] for working registers live as `@matchEnd` registers, or `-1`
  /// for non-`@matchEnd` registers. Empty (`_emptyInt32List`) when rank
  /// tracking is inactive or no `@matchEnd` register is live.
  final Int32List matchEndRanks;

  /// Maximum rank in [matchEndRanks], or `-1` when no `@matchEnd` register is
  /// live.
  final int maxMatchEndRank;

  final bool hasBarrierAsserts;
}

@immutable
final class _StateKey {
  _StateKey({
    required this.atStart,
    required this.prevKind,
    required this.itemStateIds,
    required this.flatEffThists,
    required this.normRegs,
    required this.normMatchEndRanks,
  }) : _hash = Object.hash(
         atStart,
         prevKind,
         Object.hashAll(itemStateIds),
         Object.hashAll(flatEffThists),
         Object.hashAll(normRegs),
         Object.hashAll(normMatchEndRanks),
       );

  final bool atStart;
  final _PrevCharKind prevKind;
  final Int32List itemStateIds;
  final Int32List flatEffThists;
  final Int32List normRegs;
  final Int32List normMatchEndRanks;
  final int _hash;

  @override
  int get hashCode => _hash;

  @override
  bool operator ==(Object other) {
    if (identical(this, other)) return true;
    if (other is! _StateKey ||
        _hash != other._hash ||
        atStart != other.atStart ||
        prevKind != other.prevKind) {
      return false;
    }
    return _int32ListEquals(itemStateIds, other.itemStateIds) &&
        _int32ListEquals(flatEffThists, other.flatEffThists) &&
        _int32ListEquals(normRegs, other.normRegs) &&
        _int32ListEquals(normMatchEndRanks, other.normMatchEndRanks);
  }
}

@immutable
final class _TagCmdKey {
  _TagCmdKey(this.ops) : _hash = Object.hashAll(ops);

  final List<IrTagOp> ops;
  final int _hash;

  @override
  int get hashCode => _hash;

  @override
  bool operator ==(Object other) {
    if (identical(this, other)) return true;
    if (other is! _TagCmdKey ||
        _hash != other._hash ||
        ops.length != other.ops.length) {
      return false;
    }
    for (var i = 0; i < ops.length; i++) {
      if (ops[i] != other.ops[i]) return false;
    }
    return true;
  }
}

final class _StepSigKey {
  _StepSigKey(this.groupId, this.prevKind, this.indices)
    : _hash = Object.hash(groupId, prevKind, Object.hashAll(indices));

  final int groupId;
  final _PrevCharKind prevKind;
  final List<int> indices;
  final int _hash;

  @override
  int get hashCode => _hash;

  @override
  bool operator ==(Object other) {
    if (identical(this, other)) return true;
    if (other is! _StepSigKey ||
        _hash != other._hash ||
        groupId != other.groupId ||
        prevKind != other.prevKind ||
        indices.length != other.indices.length) {
      return false;
    }
    for (var i = 0; i < indices.length; i++) {
      if (indices[i] != other.indices[i]) return false;
    }
    return true;
  }
}

final class _Determinizer {
  _Determinizer(
    this.tnfa, {
    required this.unicode,
    required this.matchPolicy,
    required this.maxTdfaStates,
  }) : _alphabet = tnfa.alphabet,
       _classCount = tnfa.alphabet.classCount,
       _ecAssertMask = Uint8List(tnfa.alphabet.classCount),
       _outputRegisterCount = tnfa.tagCount,
       _nextWorkingReg = tnfa.tagCount,
       _closStamp = Int32List(tnfa.states.length),
       _closMaxRank = Int32List(tnfa.states.length),
       _coreOutIdx = Int32List(tnfa.states.length),
       _epsNeeds = _computeEpsNeeds(tnfa),
       _ruleTagOffset = Int32List(tnfa.rules.length),
       _ruleTagCount = Int32List(tnfa.rules.length),
       _ruleMatchEndLocalTag = Int32List(tnfa.rules.length) {
    for (var ec = 1; ec < _classCount; ec++) {
      var mask = 1;
      if (_alphabet.isLineTerminatorClass(ec)) mask |= 2;
      if (_alphabet.isAsciiWordClass(ec)) mask |= 4;
      if (_alphabet.isUnicodeIgnoreCaseWordClass(ec)) mask |= 8;
      if (_alphabet.isTrailSurrogateClass(ec)) mask |= 16;
      _ecAssertMask[ec] = mask;
    }
    var maxRuleTags = 0;
    var anyMatchEnd = false;
    for (var r = 0; r < tnfa.rules.length; r++) {
      final rule = tnfa.rules[r];
      _ruleTagOffset[r] = rule.tagOffset;
      _ruleTagCount[r] = rule.tagCount;
      final meLocal = rule.matchEndTag != null
          ? rule.matchEndTag! - rule.tagOffset
          : -1;
      _ruleMatchEndLocalTag[r] = meLocal;
      if (meLocal >= 0) {
        anyMatchEnd = true;
      }
      if (rule.tagCount > maxRuleTags) {
        maxRuleTags = rule.tagCount;
      }
    }
    _trackMatchEndRanks =
        matchPolicy == MatchPolicy.longestMatch && anyMatchEnd;
    _tagSeen = Int32List(maxRuleTags);
  }

  final Tnfa tnfa;
  final bool unicode;
  final MatchPolicy matchPolicy;
  final int maxTdfaStates;

  final AlphabetPartition _alphabet;
  final int _classCount;
  final Uint8List _ecAssertMask;
  final int _outputRegisterCount;
  final Int32List _ruleTagOffset;
  final Int32List _ruleTagCount;
  final Int32List _ruleMatchEndLocalTag;
  final Uint8List _epsNeeds;
  late final bool _trackMatchEndRanks;

  // Reusable DFS & tag-history scratch buffers.
  final Int32List _closStamp;
  final Int32List _closMaxRank;
  final Int32List _coreOutIdx;
  int _stamp = 0;
  final List<_DfsFrame> _dfsStack = <_DfsFrame>[];
  final List<int> _thistTag = <int>[];
  final List<int> _thistParent = <int>[];
  late final Int32List _tagSeen;
  int _tagSeenStamp = 0;

  // Working register allocator (disjoint from OutRegs `[0, T)`).
  int _nextWorkingReg;
  int? _cycleTempReg;

  // State & tag-command intern tables.
  final List<TdfaState> _states = <TdfaState>[];
  final List<_InternalState> _internalStates = <_InternalState>[];
  final Map<_StateKey, int> _stateByKey = <_StateKey, int>{};
  final List<int> _worklist = <int>[];

  final List<List<IrTagOp>> _tagCommands = <List<IrTagOp>>[const <IrTagOp>[]];
  final Map<_TagCmdKey, int> _tagCmdByKey = <_TagCmdKey, int>{
    _TagCmdKey(const <IrTagOp>[]): 0,
  };

  Tdfa run() {
    final tdfaRules = <TdfaRule>[
      for (final r in tnfa.rules)
        TdfaRule(
          id: r.id,
          name: r.name,
          matchEndReg: r.matchEndTag,
          captures: <TdfaCapture>[
            for (final c in r.captures)
              TdfaCapture(
                group: c.group,
                name: c.name,
                startReg: c.startTag,
                endReg: c.endTag,
              ),
          ],
        ),
    ];

    // 0-rule or all-dead scanner: synthesize 1 non-accepting dead state `0`
    // so `ScannerIr.validate()` Invariant 15 (`states.isNotEmpty`) holds.
    if (tnfa.start == null) {
      return Tdfa(
        unicode: unicode,
        unicodeIgnoreCaseWordBoundary: false,
        matchPolicy: matchPolicy,
        alphabet: _alphabet,
        rules: tdfaRules,
        startStates: TdfaStartStates.uniform(0),
        registerCount: _outputRegisterCount,
        outputRegisterCount: _outputRegisterCount,
        needsMarker: false,
        fallbackAnalyzed: false,
        fallthru: null,
        tagCommands: _tagCommands,
        states: <TdfaState>[TdfaState(id: 0)],
      );
    }

    // Build initial rule seeds directly from `tnfa.ruleStarts[r]` with
    // rule-local `tvers` filled with `kNilVer (-1)`.
    final startSeeds = <_Seed>[];
    for (var r = 0; r < tnfa.rules.length; r++) {
      final entry = tnfa.ruleStarts[r];
      if (entry == null) continue;
      final tagCount = _ruleTagCount[r];
      final initTvers = tagCount == 0
          ? _emptyInt32List
          : (Int32List(tagCount)..fillRange(0, tagCount, _kNilVer));
      startSeeds.add(_Seed(entry.id, r, initTvers));
    }

    // Intern all 5 StartContexts. Identical projected kernels automatically
    // collapse to the exact same start state ID!
    final startOfInput = _internStartContext(
      startSeeds,
      atStart: true,
      prevKind: _PrevCharKind.other,
    );
    final afterLineTerminator = _internStartContext(
      startSeeds,
      atStart: false,
      prevKind: _PrevCharKind.lineTerminator,
    );
    final afterWord = _internStartContext(
      startSeeds,
      atStart: false,
      prevKind: _PrevCharKind.asciiWord,
    );
    final afterUnicodeIgnoreCaseWord =
        unicode && tnfa.hasUnicodeIgnoreCaseWordBoundary
        ? _internStartContext(
            startSeeds,
            atStart: false,
            prevKind: _PrevCharKind.unicodeIcOnlyWord,
          )
        : afterWord;
    final afterLeadSurrogate = _internStartContext(
      startSeeds,
      atStart: false,
      prevKind: unicode ? _PrevCharKind.leadSurrogate : _PrevCharKind.other,
    );
    final afterNonWord = _internStartContext(
      startSeeds,
      atStart: false,
      prevKind: _PrevCharKind.other,
    );

    final startStates = TdfaStartStates(
      startOfInput: startOfInput,
      afterLineTerminator: afterLineTerminator,
      afterWord: afterWord,
      afterUnicodeIgnoreCaseWord: afterUnicodeIgnoreCaseWord,
      afterLeadSurrogate: afterLeadSurrogate,
      afterNonWord: afterNonWord,
    );

    // Worklist BFS expansion.
    var cursor = 0;
    while (cursor < _worklist.length) {
      final stateId = _worklist[cursor++];
      _expandState(_internalStates[stateId], _states[stateId]);
    }

    return Tdfa(
      unicode: unicode,
      unicodeIgnoreCaseWordBoundary:
          unicode && tnfa.hasUnicodeIgnoreCaseWordBoundary,
      matchPolicy: matchPolicy,
      alphabet: _alphabet,
      rules: tdfaRules,
      startStates: startStates,
      registerCount: _nextWorkingReg,
      outputRegisterCount: _outputRegisterCount,
      needsMarker: false,
      fallbackAnalyzed: false,
      fallthru: null,
      tagCommands: _tagCommands,
      states: _states,
    );
  }

  // -------------------------------------------------------------------------
  // Iterative epsNeeds & 4-Way Lookbehind Projection
  // -------------------------------------------------------------------------

  static Uint8List _computeEpsNeeds(Tnfa tnfa) {
    final n = tnfa.states.length;
    final needs = Uint8List(n);
    final visited = Uint8List(n);
    final stack = <int>[];

    for (var startId = 0; startId < n; startId++) {
      if (visited[startId] == 2) continue;
      stack.add(startId);
      while (stack.isNotEmpty) {
        final u = stack.last;
        if (visited[u] == 2) {
          stack.removeLast();
          continue;
        }
        final s = tnfa.states[u];
        if (visited[u] == 0) {
          visited[u] = 1;
          switch (s) {
            case TnfaAlt(:final out1, :final out2):
              if (visited[out2.id] == 0) stack.add(out2.id);
              if (visited[out1.id] == 0) stack.add(out1.id);
            case TnfaTag(:final out):
              if (visited[out.id] == 0) stack.add(out.id);
            case TnfaAssert(:final out):
              if (visited[out.id] == 0) stack.add(out.id);
            case TnfaRan() || TnfaFin():
              break;
          }
        } else {
          stack.removeLast();
          visited[u] = 2;
          switch (s) {
            case TnfaAlt(:final out1, :final out2):
              needs[u] = needs[out1.id] | needs[out2.id];
            case TnfaTag(:final out):
              needs[u] = needs[out.id];
            case TnfaAssert(:final kind, :final out):
              needs[u] = _assertNeedBit(kind) | needs[out.id];
            case TnfaRan() || TnfaFin():
              needs[u] = 0;
          }
        }
      }
    }
    return needs;
  }

  static int _assertNeedBit(LoweredAssertionKind kind) => switch (kind) {
    LoweredAssertionKind.startOfInput => _kNeedAtStart,
    LoweredAssertionKind.startOfLine => _kNeedAtStart | _kNeedLineTerm,
    LoweredAssertionKind.wordBoundaryAscii ||
    LoweredAssertionKind.nonWordBoundaryAscii => _kNeedAsciiOnlyWord,
    LoweredAssertionKind.wordBoundaryUnicodeIgnoreCase ||
    LoweredAssertionKind.nonWordBoundaryUnicodeIgnoreCase =>
      _kNeedUnicodeIcWord,
    LoweredAssertionKind.notAfterLeadSurrogate => _kNeedLeadSurr,
    LoweredAssertionKind.endOfInput ||
    LoweredAssertionKind.endOfLine ||
    LoweredAssertionKind.notTrailSurrogate => 0,
  };

  static (bool, _PrevCharKind) _projectContext(
    bool atStart,
    _PrevCharKind prevKind,
    int mask,
  ) {
    final projAtStart = (mask & _kNeedAtStart) != 0 && atStart;
    if (mask == 0) {
      return (projAtStart, _PrevCharKind.other);
    }
    final projPrevKind = switch (prevKind) {
      _PrevCharKind.lineTerminator =>
        (!projAtStart && (mask & _kNeedLineTerm) != 0)
            ? _PrevCharKind.lineTerminator
            : _PrevCharKind.other,
      _PrevCharKind.asciiWord =>
        (mask & (_kNeedAsciiOnlyWord | _kNeedUnicodeIcWord)) != 0
            ? _PrevCharKind.asciiWord
            : _PrevCharKind.other,
      _PrevCharKind.unicodeIcOnlyWord =>
        (mask & _kNeedUnicodeIcWord) != 0
            ? ((mask & _kNeedAsciiOnlyWord) != 0
                  ? _PrevCharKind.unicodeIcOnlyWord
                  : _PrevCharKind.asciiWord)
            : _PrevCharKind.other,
      _PrevCharKind.leadSurrogate =>
        (mask & _kNeedLeadSurr) != 0
            ? _PrevCharKind.leadSurrogate
            : _PrevCharKind.other,
      _PrevCharKind.other => _PrevCharKind.other,
    };
    return (projAtStart, projPrevKind);
  }

  _PrevCharKind _prevKindForClass(int ec) {
    if (_alphabet.isLineTerminatorClass(ec)) {
      return _PrevCharKind.lineTerminator;
    }
    if (_alphabet.isAsciiWordClass(ec)) {
      return _PrevCharKind.asciiWord;
    }
    if (unicode && _alphabet.isUnicodeIgnoreCaseWordClass(ec)) {
      return _PrevCharKind.unicodeIcOnlyWord;
    }
    if (unicode && _alphabet.isLeadSurrogateClass(ec)) {
      return _PrevCharKind.leadSurrogate;
    }
    return _PrevCharKind.other;
  }

  static bool _isLookbehindAssert(LoweredAssertionKind kind) =>
      kind == LoweredAssertionKind.startOfInput ||
      kind == LoweredAssertionKind.startOfLine ||
      kind == LoweredAssertionKind.notAfterLeadSurrogate;

  static bool _evalLookbehindAssert(
    LoweredAssertionKind kind,
    bool atStart,
    _PrevCharKind prevKind,
  ) => switch (kind) {
    LoweredAssertionKind.startOfInput => atStart,
    LoweredAssertionKind.startOfLine =>
      atStart || prevKind == _PrevCharKind.lineTerminator,
    LoweredAssertionKind.notAfterLeadSurrogate =>
      prevKind != _PrevCharKind.leadSurrogate,
    _ => false,
  };

  bool _evalAnyAssert(
    LoweredAssertionKind kind,
    bool atStart,
    _PrevCharKind prevKind,
    int ec,
  ) {
    switch (kind) {
      case LoweredAssertionKind.startOfInput:
        return atStart;
      case LoweredAssertionKind.startOfLine:
        return atStart || prevKind == _PrevCharKind.lineTerminator;
      case LoweredAssertionKind.notAfterLeadSurrogate:
        return prevKind != _PrevCharKind.leadSurrogate;
      case LoweredAssertionKind.endOfInput:
        return ec == 0;
      case LoweredAssertionKind.endOfLine:
        return ec == 0 || _alphabet.isLineTerminatorClass(ec);
      case LoweredAssertionKind.notTrailSurrogate:
        return ec == 0 || !_alphabet.isTrailSurrogateClass(ec);
      case LoweredAssertionKind.wordBoundaryAscii:
        final prevW = prevKind == _PrevCharKind.asciiWord;
        final nextW = ec != 0 && _alphabet.isAsciiWordClass(ec);
        return prevW != nextW;
      case LoweredAssertionKind.nonWordBoundaryAscii:
        final prevW = prevKind == _PrevCharKind.asciiWord;
        final nextW = ec != 0 && _alphabet.isAsciiWordClass(ec);
        return prevW == nextW;
      case LoweredAssertionKind.wordBoundaryUnicodeIgnoreCase:
        final prevW =
            prevKind == _PrevCharKind.asciiWord ||
            prevKind == _PrevCharKind.unicodeIcOnlyWord;
        final nextW =
            ec != 0 &&
            (_alphabet.isAsciiWordClass(ec) ||
                _alphabet.isUnicodeIgnoreCaseWordClass(ec));
        return prevW != nextW;
      case LoweredAssertionKind.nonWordBoundaryUnicodeIgnoreCase:
        final prevW =
            prevKind == _PrevCharKind.asciiWord ||
            prevKind == _PrevCharKind.unicodeIcOnlyWord;
        final nextW =
            ec != 0 &&
            (_alphabet.isAsciiWordClass(ec) ||
                _alphabet.isUnicodeIgnoreCaseWordClass(ec));
        return prevW == nextW;
    }
  }

  // -------------------------------------------------------------------------
  // Stamp & Tag-History Arena Helpers
  // -------------------------------------------------------------------------

  int _nextStamp() {
    _stamp++;
    if (_stamp >= 0x3FFFFFFF) {
      _closStamp.fillRange(0, _closStamp.length, 0);
      _stamp = 1;
    }
    return _stamp;
  }

  int _pushThist(int parent, int packed) {
    final idx = _thistTag.length;
    _thistTag.add(packed);
    _thistParent.add(parent);
    return idx;
  }

  List<int> _canonicalizeThist(int head) {
    if (head < 0) return const <int>[];
    if (_thistParent[head] < 0) return <int>[_thistTag[head]];

    _tagSeenStamp++;
    if (_tagSeenStamp >= 0x3FFFFFFF) {
      _tagSeen.fillRange(0, _tagSeen.length, 0);
      _tagSeenStamp = 1;
    }
    final seenStamp = _tagSeenStamp;
    final entries = <int>[];
    var cur = head;
    while (cur >= 0) {
      final packed = _thistTag[cur];
      final localTag = packed >>> 1;
      if (_tagSeen[localTag] != seenStamp) {
        _tagSeen[localTag] = seenStamp;
        entries.add(packed);
      }
      cur = _thistParent[cur];
    }
    entries.sort();
    return entries;
  }

  /// Returns `true` iff this [TnfaFin] achieves effective `matchEnd == pos`
  /// (Tier 1), versus `matchEnd < pos` from an earlier-step `@matchEnd` tag
  /// (Tier 2).
  bool _isTier1FullMatch(int ruleId, Int32List tvers, List<int> effThist) {
    final meLocal = _ruleMatchEndLocalTag[ruleId];
    if (meLocal < 0) return true;
    for (var i = 0; i < effThist.length; i++) {
      if ((effThist[i] >>> 1) == meLocal) {
        // Written in the current closure at `pos` => effectiveEnd == pos.
        return true;
      }
    }
    // Not written at `pos`: Tier 1 iff never set at an earlier step (`< 0`).
    return tvers[meLocal] < 0;
  }

  /// Returns the chronological rank of a live `@matchEnd` working register
  /// [reg] relative to [srcState] (fresh temporary registers `>= tempBase`
  /// strictly dominate all inherited ranks from [srcState]).
  int _lookupMatchEndRank(_InternalState? srcState, int reg, int tempBase) {
    if (reg >= tempBase) {
      return (srcState?.maxMatchEndRank ?? -1) + 1;
    }
    assert(
      srcState != null,
      'Inherited @matchEnd working register $reg requires a source state',
    );
    final regs = srcState!.regs;
    final ranks = srcState.matchEndRanks;
    for (var i = 0; i < regs.length; i++) {
      if (regs[i] == reg) {
        final rank = ranks[i];
        assert(
          rank >= 0,
          'Live @matchEnd register $reg missing rank in state ${srcState.id}',
        );
        return rank;
      }
    }
    assert(
      false,
      'Inherited @matchEnd register $reg not found in state ${srcState.id}',
    );
    return 0;
  }

  /// Returns the effective-end chronological rank for a [TnfaFin] candidate
  /// under `MatchPolicy.longestMatch`: [_kTier1Rank] when `effectiveEnd == pos`
  /// (Tier 1), or the non-negative `@matchEnd` register rank when
  /// `effectiveEnd < pos` (Tier 2).
  int _longestMatchFinRank(
    int ruleId,
    Int32List tvers,
    List<int> effThist,
    _InternalState? srcState,
    int tempBase,
  ) {
    if (_isTier1FullMatch(ruleId, tvers, effThist)) {
      return _kTier1Rank;
    }
    if (!_trackMatchEndRanks) {
      return 0;
    }
    final meLocal = _ruleMatchEndLocalTag[ruleId];
    return _lookupMatchEndRank(srcState, tvers[meLocal], tempBase);
  }

  bool _beatsLongestMatchFin({
    required int candRuleId,
    required int candRank,
    required int bestRuleId,
    required int bestRank,
  }) {
    if (candRank != bestRank) return candRank > bestRank;
    return candRuleId < bestRuleId;
  }

  /// Returns the effective `@matchEnd` dominance rank of [frame] during closure
  /// traversal (`0` when `longestMatch` lookahead ranking does not apply, so
  /// first-visit pruning behaves identically to boolean `closStamp`).
  int _frameRank(_DfsFrame frame, _InternalState? srcState, int tempBase) {
    if (matchPolicy != MatchPolicy.longestMatch) {
      return 0;
    }
    final meLocal = _ruleMatchEndLocalTag[frame.ruleId];
    if (meLocal < 0) {
      return 0;
    }
    if (frame.hasMatchEndInThist || frame.tvers[meLocal] < 0) {
      return _kTier1Rank;
    }
    if (!_trackMatchEndRanks) {
      return 0;
    }
    return _lookupMatchEndRank(srcState, frame.tvers[meLocal], tempBase);
  }

  // -------------------------------------------------------------------------
  // Stage 1: Linear-Time `closureBeforeLookahead`
  // -------------------------------------------------------------------------

  List<_KernelItem> _closureBeforeLookahead(
    List<_Seed> seeds, {
    required bool atStart,
    required _PrevCharKind prevKind,
    required _InternalState? srcState,
    required int tempBase,
  }) {
    _thistTag.clear();
    _thistParent.clear();
    _dfsStack.clear();

    final stamp = _nextStamp();
    for (var i = seeds.length - 1; i >= 0; i--) {
      final seed = seeds[i];
      _dfsStack.add(
        _DfsFrame(seed.stateId, seed.ruleId, seed.tvers, -1, false),
      );
    }

    final rawOut = <_KernelItem?>[];
    int? bestFinIdx;
    var bestFinRuleId = -1;
    var bestFinRank = -1;

    while (_dfsStack.isNotEmpty) {
      final frame = _dfsStack.removeLast();
      final stateId = frame.stateId;
      final s = tnfa.states[stateId];

      // Check & mark rank-aware dominance ON POP (never on push!): a later DFS
      // branch reaching `stateId` with a strictly higher `@matchEnd` rank
      // supersedes an earlier shorter-prefix branch inside shared lookahead
      // states.
      final frameRank = _frameRank(frame, srcState, tempBase);
      if (_closStamp[stateId] == stamp) {
        if (frameRank <= _closMaxRank[stateId]) continue;
        _closMaxRank[stateId] = frameRank;
      } else {
        _closStamp[stateId] = stamp;
        _closMaxRank[stateId] = frameRank;
        _coreOutIdx[stateId] = -1;
      }

      switch (s) {
        case TnfaAlt(:final out1, :final out2):
          _dfsStack.add(
            _DfsFrame(
              out2.id,
              frame.ruleId,
              frame.tvers,
              frame.thistHead,
              frame.hasMatchEndInThist,
            ),
          );
          _dfsStack.add(
            _DfsFrame(
              out1.id,
              frame.ruleId,
              frame.tvers,
              frame.thistHead,
              frame.hasMatchEndInThist,
            ),
          );

        case TnfaTag(:final tagId, :final isNegative, :final out):
          final localTag = tagId - _ruleTagOffset[frame.ruleId];
          final packed = (localTag << 1) | (isNegative ? 1 : 0);
          final nextHead = _pushThist(frame.thistHead, packed);
          final nextHasMe =
              frame.hasMatchEndInThist ||
              (!isNegative && localTag == _ruleMatchEndLocalTag[frame.ruleId]);
          _dfsStack.add(
            _DfsFrame(out.id, frame.ruleId, frame.tvers, nextHead, nextHasMe),
          );

        case TnfaAssert(:final kind, :final out):
          if (_isLookbehindAssert(kind)) {
            if (_evalLookbehindAssert(kind, atStart, prevKind)) {
              _dfsStack.add(
                _DfsFrame(
                  out.id,
                  frame.ruleId,
                  frame.tvers,
                  frame.thistHead,
                  frame.hasMatchEndInThist,
                ),
              );
            }
          } else {
            // Lookahead or word-boundary barrier: pause here (tombstoning any
            // superseded lower-rank item at `stateId`).
            final prevIdx = _coreOutIdx[stateId];
            if (prevIdx >= 0) {
              rawOut[prevIdx] = null;
            }
            _coreOutIdx[stateId] = rawOut.length;
            rawOut.add(
              _KernelItem(
                stateId,
                frame.ruleId,
                frame.tvers,
                _canonicalizeThist(frame.thistHead),
              ),
            );
          }

        case TnfaRan():
          final prevIdx = _coreOutIdx[stateId];
          if (prevIdx >= 0) {
            rawOut[prevIdx] = null;
          }
          _coreOutIdx[stateId] = rawOut.length;
          rawOut.add(
            _KernelItem(
              stateId,
              frame.ruleId,
              frame.tvers,
              _canonicalizeThist(frame.thistHead),
            ),
          );

        case TnfaFin(:final ruleId):
          final effThist = _canonicalizeThist(frame.thistHead);
          if (matchPolicy == MatchPolicy.leftmostFirst) {
            rawOut.add(_KernelItem(stateId, ruleId, frame.tvers, effThist));
            // Under leftmostFirst, no lower-priority path can beat an
            // unconditional FinState.
            _dfsStack.clear();
          } else {
            final candRank = _longestMatchFinRank(
              ruleId,
              frame.tvers,
              effThist,
              srcState,
              tempBase,
            );
            if (bestFinIdx == null) {
              bestFinIdx = rawOut.length;
              bestFinRuleId = ruleId;
              bestFinRank = candRank;
              rawOut.add(_KernelItem(stateId, ruleId, frame.tvers, effThist));
            } else if (_beatsLongestMatchFin(
              candRuleId: ruleId,
              candRank: candRank,
              bestRuleId: bestFinRuleId,
              bestRank: bestFinRank,
            )) {
              // Tombstone old Fin and append new Fin at current DFS position
              // so relative ordering with any barrier TnfaAsserts is preserved.
              rawOut[bestFinIdx] = null;
              bestFinIdx = rawOut.length;
              bestFinRuleId = ruleId;
              bestFinRank = candRank;
              rawOut.add(_KernelItem(stateId, ruleId, frame.tvers, effThist));
            }
          }
      }
    }

    final result = <_KernelItem>[];
    for (var i = 0; i < rawOut.length; i++) {
      final item = rawOut[i];
      if (item != null) {
        result.add(item);
      }
    }
    return result;
  }

  // -------------------------------------------------------------------------
  // State Scrubbing, Canonical Key & Bijective `internState`
  // -------------------------------------------------------------------------

  int _internStartContext(
    List<_Seed> startSeeds, {
    required bool atStart,
    required _PrevCharKind prevKind,
  }) {
    final kernel = _closureBeforeLookahead(
      startSeeds,
      atStart: atStart,
      prevKind: prevKind,
      srcState: null,
      tempBase: _nextWorkingReg,
    );
    final (stateId, _) = _internKernel(
      kernel,
      atStart: atStart,
      prevKind: prevKind,
      srcState: null,
      tempBase: _nextWorkingReg,
      nextTempReg: _nextWorkingReg,
    );
    return stateId;
  }

  (int, int) _internKernel(
    List<_KernelItem> kernel, {
    required bool atStart,
    required _PrevCharKind prevKind,
    required _InternalState? srcState,
    required int tempBase,
    required int nextTempReg,
  }) {
    // Scrub overwritten slots to _kOverwritten (-2) and gather barrier mask.
    var barrierMask = 0;
    var hasBarriers = false;
    var totalFlatThistLen = 0;
    var totalTversLen = 0;

    for (var i = 0; i < kernel.length; i++) {
      final item = kernel[i];
      if (tnfa.states[item.tnfaState] is TnfaAssert) {
        hasBarriers = true;
        barrierMask |= _epsNeeds[item.tnfaState];
      }
      if (item.effThist.isNotEmpty && item.tvers.isNotEmpty) {
        final scrubbed = Int32List.fromList(item.tvers);
        for (var j = 0; j < item.effThist.length; j++) {
          scrubbed[item.effThist[j] >>> 1] = _kOverwritten;
        }
        item.tvers = scrubbed;
      }
      totalFlatThistLen += 1 + item.effThist.length;
      totalTversLen += item.tvers.length;
    }

    final (projAtStart, projPrevKind) = _projectContext(
      atStart,
      prevKind,
      barrierMask,
    );

    // Build canonical alpha-normalized key & first-appearance `yRegs`.
    final itemStateIds = Int32List(kernel.length);
    final flatEffThists = Int32List(totalFlatThistLen);
    final normRegs = Int32List(totalTversLen);
    final yRegs = <int>[];
    Map<int, int>? regToNorm;

    var thistPos = 0;
    var regPos = 0;
    for (var i = 0; i < kernel.length; i++) {
      final item = kernel[i];
      itemStateIds[i] = item.tnfaState;

      final eff = item.effThist;
      flatEffThists[thistPos++] = eff.length;
      for (var j = 0; j < eff.length; j++) {
        flatEffThists[thistPos++] = eff[j];
      }

      final tvers = item.tvers;
      for (var j = 0; j < tvers.length; j++) {
        final r = tvers[j];
        if (r < 0) {
          normRegs[regPos++] = r;
        } else {
          int normIdx;
          if (regToNorm != null) {
            final existing = regToNorm[r];
            if (existing != null) {
              normIdx = existing;
            } else {
              normIdx = yRegs.length;
              yRegs.add(r);
              regToNorm[r] = normIdx;
            }
          } else {
            var found = -1;
            for (var k = 0; k < yRegs.length; k++) {
              if (yRegs[k] == r) {
                found = k;
                break;
              }
            }
            if (found >= 0) {
              normIdx = found;
            } else {
              normIdx = yRegs.length;
              yRegs.add(r);
              if (yRegs.length > 8) {
                regToNorm = <int, int>{
                  for (var k = 0; k < yRegs.length; k++) yRegs[k]: k,
                };
              }
            }
          }
          normRegs[regPos++] = normIdx;
        }
      }
    }

    // Compute canonical compressed chronological ranks for live `@matchEnd`
    // registers when tracking Tier-2 longestMatch lookahead ordering.
    var normMatchEndRanks = _emptyInt32List;
    var maxMatchEndRank = -1;
    if (_trackMatchEndRanks && yRegs.isNotEmpty) {
      final isLiveMatchEnd = Uint8List(yRegs.length);
      var anyLiveMatchEnd = false;
      var slotPos = 0;
      for (var i = 0; i < kernel.length; i++) {
        final item = kernel[i];
        final tversLen = item.tvers.length;
        final meLocal = _ruleMatchEndLocalTag[item.ruleId];
        if (meLocal >= 0 &&
            (hasBarriers || tnfa.states[item.tnfaState] is! TnfaFin)) {
          final normIdx = normRegs[slotPos + meLocal];
          if (normIdx >= 0) {
            isLiveMatchEnd[normIdx] = 1;
            anyLiveMatchEnd = true;
          }
        }
        slotPos += tversLen;
      }

      if (anyLiveMatchEnd) {
        final rawRanks = Int32List(yRegs.length);
        final distinctRanks = <int>[];
        for (var i = 0; i < yRegs.length; i++) {
          if (isLiveMatchEnd[i] == 0) {
            rawRanks[i] = -1;
          } else {
            final raw = _lookupMatchEndRank(srcState, yRegs[i], tempBase);
            rawRanks[i] = raw;
            if (!distinctRanks.contains(raw)) {
              distinctRanks.add(raw);
            }
          }
        }
        distinctRanks.sort();
        normMatchEndRanks = Int32List(yRegs.length);
        for (var i = 0; i < yRegs.length; i++) {
          final raw = rawRanks[i];
          normMatchEndRanks[i] = raw < 0 ? -1 : distinctRanks.indexOf(raw);
        }
        maxMatchEndRank = distinctRanks.length - 1;
      }
    }

    final key = _StateKey(
      atStart: projAtStart,
      prevKind: projPrevKind,
      itemStateIds: itemStateIds,
      flatEffThists: flatEffThists,
      normRegs: normRegs,
      normMatchEndRanks: normMatchEndRanks,
    );

    final existingId = _stateByKey[key];
    if (existingId != null) {
      // Case 2: Existing state — coalesce fresh temps directly into target
      // `xRegs` and emit parallel-copy assignment for moved old working regs.
      final xRegs = _internalStates[existingId].regs;
      final copies = <int, int>{};
      final pendingSetPos = <int>[];
      for (var i = 0; i < yRegs.length; i++) {
        final yReg = yRegs[i];
        final xReg = xRegs[i];
        if (yReg >= tempBase) {
          pendingSetPos.add(xReg);
        } else if (yReg != xReg) {
          copies[xReg] = yReg;
        }
      }
      final ops = _lowerParallelAssign(copies, pendingSetPos);
      final cmdId = _internTagCommand(ops);
      return (existingId, cmdId);
    }

    // Case 1: New state — enforce strict maxTdfaStates guard synchronously.
    if (_states.length >= maxTdfaStates) {
      throw ScannerCompileException(
        'TDFA state count exceeded maxTdfaStates ($maxTdfaStates)',
      );
    }

    final tempSpan = nextTempReg - tempBase;
    final tempToPerm = tempSpan > 0
        ? (Int32List(tempSpan)..fillRange(0, tempSpan, -1))
        : _emptyInt32List;
    final permYRegs = Int32List(yRegs.length);
    final pendingSetPos = <int>[];

    for (var i = 0; i < yRegs.length; i++) {
      final r = yRegs[i];
      if (r >= tempBase) {
        final perm = _nextWorkingReg++;
        tempToPerm[r - tempBase] = perm;
        permYRegs[i] = perm;
        pendingSetPos.add(perm);
      } else {
        permYRegs[i] = r;
      }
    }

    if (pendingSetPos.isNotEmpty) {
      // Never mutate kernel[i].tvers in place: TnfaAlt fans out `tvers` by
      // reference, so >=2 kernel items with empty effThist may alias the same
      // Int32List. Mutating in place would double-remap already-assigned
      // permanent registers >= tempBase on subsequent aliased items.
      for (var i = 0; i < kernel.length; i++) {
        final tvers = kernel[i].tvers;
        var hasTemp = false;
        for (var j = 0; j < tvers.length; j++) {
          if (tvers[j] >= tempBase) {
            hasTemp = true;
            break;
          }
        }
        if (hasTemp) {
          final mapped = Int32List(tvers.length);
          for (var j = 0; j < tvers.length; j++) {
            final r = tvers[j];
            if (r >= tempBase) {
              final perm = tempToPerm[r - tempBase];
              assert(
                perm >= _outputRegisterCount && perm < _nextWorkingReg,
                'Unmapped temporary register $r (tempBase=$tempBase)',
              );
              mapped[j] = perm;
            } else {
              mapped[j] = r;
            }
          }
          kernel[i].tvers = mapped;
        }
      }
    }

    pendingSetPos.sort();
    final cmdId = _internTagCommand(<IrTagOp>[
      for (final dst in pendingSetPos) IrTagOp.setPos(dst),
    ]);

    final newId = _states.length;
    _states.add(TdfaState(id: newId));
    _internalStates.add(
      _InternalState(
        id: newId,
        atStart: projAtStart,
        prevKind: projPrevKind,
        items: kernel,
        regs: permYRegs,
        matchEndRanks: normMatchEndRanks,
        maxMatchEndRank: maxMatchEndRank,
        hasBarrierAsserts: hasBarriers,
      ),
    );
    _stateByKey[key] = newId;
    _worklist.add(newId);
    return (newId, cmdId);
  }

  // -------------------------------------------------------------------------
  // Stage 2: State Expansion (Fast Path vs. Per-ec Barrier Closure)
  // -------------------------------------------------------------------------

  void _expandState(_InternalState internal, TdfaState outState) {
    if (!internal.hasBarrierAsserts) {
      _expandFastPath(internal, outState);
    } else {
      _expandWithBarriers(internal, outState);
    }
  }

  void _expandFastPath(_InternalState internal, TdfaState outState) {
    // 1. Unconditional acceptance (at most 1 FinState survives Stage 1).
    _KernelItem? winningFin;
    final buckets = List<List<_KernelItem>?>.filled(_classCount, null);
    final idxBuckets = List<List<int>?>.filled(_classCount, null);

    for (var i = 0; i < internal.items.length; i++) {
      final item = internal.items[i];
      final s = tnfa.states[item.tnfaState];
      if (s is TnfaFin) {
        winningFin = item;
      } else if (s is TnfaRan) {
        final classes = s.classes;
        for (var j = 0; j < classes.length; j++) {
          final ec = classes[j];
          var bucket = buckets[ec];
          if (bucket == null) {
            bucket = <_KernelItem>[];
            buckets[ec] = bucket;
            idxBuckets[ec] = <int>[];
          }
          bucket.add(item);
          idxBuckets[ec]!.add(i);
        }
      }
    }

    if (winningFin != null) {
      final cmd = _emitFinalTagCmd(
        winningFin.ruleId,
        winningFin.tvers,
        winningFin.effThist,
      );
      outState.acceptRule = winningFin.ruleId;
      outState.finalTagCmd = cmd;
      outState.eofAcceptRule = winningFin.ruleId;
      outState.eofTagCmd = cmd;
    }

    // 2. Outgoing transitions in strictly ascending classId order, reusing
    // `_stepAndIntern` across equivalence classes that step the exact same
    // active kernel subsequence with the same `nextPrevKind`.
    final stepCache = <_StepSigKey, (int?, int)>{};
    for (var ec = 1; ec < _classCount; ec++) {
      final ranItems = buckets[ec];
      if (ranItems == null) continue;
      final key = _StepSigKey(0, _prevKindForClass(ec), idxBuckets[ec]!);
      final cached = stepCache[key];
      final (toId, tagCmd) =
          cached ?? (stepCache[key] = _stepAndIntern(internal, ec, ranItems));
      if (toId != null) {
        outState.transitions.add(
          TdfaTransition(classId: ec, to: toId, tagCmd: tagCmd),
        );
      }
    }
  }

  void _expandWithBarriers(_InternalState internal, TdfaState outState) {
    final acceptRuleForEc = List<int?>.filled(_classCount, null);
    final acceptCmdForEc = Int32List(_classCount);
    final transToForEc = List<int?>.filled(_classCount, null);
    final transCmdForEc = Int32List(_classCount);

    final seenMask = Uint8List(32);
    final finRuleByMask = List<int?>.filled(32, null);
    final finCmdByMask = Int32List(32);
    final ranBuckets = List<List<_KernelItem>?>.filled(_classCount, null);
    final ranIdxBuckets = List<List<int>?>.filled(_classCount, null);
    final stepCache = <_StepSigKey, (int?, int)>{};

    for (var ec = 0; ec < _classCount; ec++) {
      final mask = _ecAssertMask[ec];
      if (seenMask[mask] == 0) {
        seenMask[mask] = 1;
        final (finItem, allRanItems) = _closureForAssertMask(internal, ec);
        if (finItem != null) {
          finRuleByMask[mask] = finItem.ruleId;
          finCmdByMask[mask] = _emitFinalTagCmd(
            finItem.ruleId,
            finItem.tvers,
            finItem.effThist,
          );
        }
        if (ec != 0 && allRanItems.isNotEmpty) {
          for (var i = 0; i < allRanItems.length; i++) {
            final item = allRanItems[i];
            final classes = (tnfa.states[item.tnfaState] as TnfaRan).classes;
            for (var j = 0; j < classes.length; j++) {
              final c = classes[j];
              if (_ecAssertMask[c] == mask) {
                var bucket = ranBuckets[c];
                if (bucket == null) {
                  bucket = <_KernelItem>[];
                  ranBuckets[c] = bucket;
                  ranIdxBuckets[c] = <int>[];
                }
                bucket.add(item);
                ranIdxBuckets[c]!.add(i);
              }
            }
          }
        }
      }
      acceptRuleForEc[ec] = finRuleByMask[mask];
      acceptCmdForEc[ec] = finCmdByMask[mask];
      if (ec != 0) {
        final ranItems = ranBuckets[ec];
        if (ranItems != null) {
          final key = _StepSigKey(
            mask,
            _prevKindForClass(ec),
            ranIdxBuckets[ec]!,
          );
          final cached = stepCache[key];
          final (toId, tagCmd) =
              cached ??
              (stepCache[key] = _stepAndIntern(internal, ec, ranItems));
          transToForEc[ec] = toId;
          transCmdForEc[ec] = tagCmd;
        }
      }
    }

    // 3-Site Acceptance Promotion: promote to unconditional accept ONLY when
    // BOTH ruleId AND tagCmdId are identical across ALL ec in [0, K) including
    // eofClass = 0.
    final r0 = acceptRuleForEc[0];
    final c0 = acceptCmdForEc[0];
    var canPromote = r0 != null;
    if (canPromote) {
      for (var ec = 1; ec < _classCount; ec++) {
        if (acceptRuleForEc[ec] != r0 || acceptCmdForEc[ec] != c0) {
          canPromote = false;
          break;
        }
      }
    }

    if (canPromote) {
      outState.acceptRule = r0;
      outState.finalTagCmd = c0;
      outState.eofAcceptRule = r0;
      outState.eofTagCmd = c0;
      for (var ec = 1; ec < _classCount; ec++) {
        final toId = transToForEc[ec];
        if (toId != null) {
          outState.transitions.add(
            TdfaTransition(
              classId: ec,
              to: toId,
              tagCmd: transCmdForEc[ec],
            ),
          );
        }
      }
    } else {
      outState.acceptRule = null;
      outState.finalTagCmd = 0;
      outState.eofAcceptRule = r0;
      outState.eofTagCmd = r0 != null ? c0 : 0;
      for (var ec = 1; ec < _classCount; ec++) {
        final toId = transToForEc[ec];
        final laRule = acceptRuleForEc[ec];
        if (toId == null && laRule == null) continue;
        outState.transitions.add(
          TdfaTransition(
            classId: ec,
            to: toId,
            tagCmd: toId != null ? transCmdForEc[ec] : 0,
            lookaheadAcceptRule: laRule,
            lookaheadTagCmd: laRule != null ? acceptCmdForEc[ec] : 0,
          ),
        );
      }
    }
  }

  (_KernelItem?, List<_KernelItem>) _closureForAssertMask(
    _InternalState internal,
    int representativeEc,
  ) {
    _thistTag.clear();
    _thistParent.clear();
    _dfsStack.clear();

    final stamp = _nextStamp();
    final items = internal.items;
    for (var i = items.length - 1; i >= 0; i--) {
      final item = items[i];
      var head = -1;
      var hasMe = false;
      final meLocal = _ruleMatchEndLocalTag[item.ruleId];
      final eff = item.effThist;
      for (var j = 0; j < eff.length; j++) {
        final packed = eff[j];
        if ((packed >>> 1) == meLocal && (packed & 1) == 0) {
          hasMe = true;
        }
        head = _pushThist(head, packed);
      }
      _dfsStack.add(
        _DfsFrame(item.tnfaState, item.ruleId, item.tvers, head, hasMe),
      );
    }

    final rawRanOut = <_KernelItem?>[];
    _KernelItem? bestFin;
    var bestFinRank = -1;

    while (_dfsStack.isNotEmpty) {
      final frame = _dfsStack.removeLast();
      final stateId = frame.stateId;
      final s = tnfa.states[stateId];

      final frameRank = _frameRank(frame, internal, _kNoTempBase);
      if (_closStamp[stateId] == stamp) {
        if (frameRank <= _closMaxRank[stateId]) continue;
        _closMaxRank[stateId] = frameRank;
      } else {
        _closStamp[stateId] = stamp;
        _closMaxRank[stateId] = frameRank;
        _coreOutIdx[stateId] = -1;
      }

      switch (s) {
        case TnfaAlt(:final out1, :final out2):
          _dfsStack.add(
            _DfsFrame(
              out2.id,
              frame.ruleId,
              frame.tvers,
              frame.thistHead,
              frame.hasMatchEndInThist,
            ),
          );
          _dfsStack.add(
            _DfsFrame(
              out1.id,
              frame.ruleId,
              frame.tvers,
              frame.thistHead,
              frame.hasMatchEndInThist,
            ),
          );

        case TnfaTag(:final tagId, :final isNegative, :final out):
          final localTag = tagId - _ruleTagOffset[frame.ruleId];
          final packed = (localTag << 1) | (isNegative ? 1 : 0);
          final nextHead = _pushThist(frame.thistHead, packed);
          final nextHasMe =
              frame.hasMatchEndInThist ||
              (!isNegative && localTag == _ruleMatchEndLocalTag[frame.ruleId]);
          _dfsStack.add(
            _DfsFrame(out.id, frame.ruleId, frame.tvers, nextHead, nextHasMe),
          );

        case TnfaAssert(:final kind, :final out):
          if (_evalAnyAssert(
            kind,
            internal.atStart,
            internal.prevKind,
            representativeEc,
          )) {
            _dfsStack.add(
              _DfsFrame(
                out.id,
                frame.ruleId,
                frame.tvers,
                frame.thistHead,
                frame.hasMatchEndInThist,
              ),
            );
          }

        case TnfaRan():
          if (representativeEc != 0) {
            final prevIdx = _coreOutIdx[stateId];
            if (prevIdx >= 0) {
              rawRanOut[prevIdx] = null;
            }
            _coreOutIdx[stateId] = rawRanOut.length;
            rawRanOut.add(
              _KernelItem(
                stateId,
                frame.ruleId,
                frame.tvers,
                _canonicalizeThist(frame.thistHead),
              ),
            );
          }

        case TnfaFin(:final ruleId):
          final effThist = _canonicalizeThist(frame.thistHead);
          if (matchPolicy == MatchPolicy.leftmostFirst) {
            bestFin = _KernelItem(stateId, ruleId, frame.tvers, effThist);
            _dfsStack.clear();
          } else {
            final candRank = _longestMatchFinRank(
              ruleId,
              frame.tvers,
              effThist,
              internal,
              _kNoTempBase,
            );
            if (bestFin == null ||
                _beatsLongestMatchFin(
                  candRuleId: ruleId,
                  candRank: candRank,
                  bestRuleId: bestFin.ruleId,
                  bestRank: bestFinRank,
                )) {
              bestFin = _KernelItem(stateId, ruleId, frame.tvers, effThist);
              bestFinRank = candRank;
            }
          }
      }
    }

    final ranOut = <_KernelItem>[
      for (var i = 0; i < rawRanOut.length; i++)
        if (rawRanOut[i] != null) rawRanOut[i]!,
    ];
    return (bestFin, ranOut);
  }

  // -------------------------------------------------------------------------
  // Consuming Step, Parallel Copy Lowering & Final Tag Command Emission
  // -------------------------------------------------------------------------

  (int?, int) _stepAndIntern(
    _InternalState src,
    int ec,
    List<_KernelItem> ranItems,
  ) {
    final tempBase = _nextWorkingReg;
    var nextTempReg = tempBase;
    final freshRegByGlobalTag = <int, int>{};
    final seeds = <_Seed>[];

    for (var i = 0; i < ranItems.length; i++) {
      final item = ranItems[i];
      final ran = tnfa.states[item.tnfaState] as TnfaRan;
      if (item.tvers.isEmpty) {
        seeds.add(_Seed(ran.out.id, item.ruleId, _emptyInt32List));
        continue;
      }

      final nextTvers = Int32List.fromList(item.tvers);
      final tagOffset = _ruleTagOffset[item.ruleId];
      final eff = item.effThist;
      for (var j = 0; j < eff.length; j++) {
        final packed = eff[j];
        final localTag = packed >>> 1;
        final isNeg = (packed & 1) != 0;
        if (isNeg) {
          // Keep kNilVer directly in tvers — never allocate a working reg!
          nextTvers[localTag] = _kNilVer;
        } else {
          final globalTag = tagOffset + localTag;
          final existing = freshRegByGlobalTag[globalTag];
          if (existing != null) {
            nextTvers[localTag] = existing;
          } else {
            final fresh = nextTempReg++;
            freshRegByGlobalTag[globalTag] = fresh;
            nextTvers[localTag] = fresh;
          }
        }
      }

      // Every live slot in nextTvers must now be either kNilVer (-1) or a valid
      // non-negative working register (>= _outputRegisterCount).
      assert(() {
        for (var j = 0; j < nextTvers.length; j++) {
          final v = nextTvers[j];
          if (v != _kNilVer && v < _outputRegisterCount) {
            return false;
          }
        }
        return true;
      }());

      seeds.add(_Seed(ran.out.id, item.ruleId, nextTvers));
    }

    final nextPrevKind = _prevKindForClass(ec);
    final kernel = _closureBeforeLookahead(
      seeds,
      atStart: false,
      prevKind: nextPrevKind,
      srcState: src,
      tempBase: tempBase,
    );
    if (kernel.isEmpty) {
      return (null, 0);
    }

    return _internKernel(
      kernel,
      atStart: false,
      prevKind: nextPrevKind,
      srcState: src,
      tempBase: tempBase,
      nextTempReg: nextTempReg,
    );
  }

  /// Lowers parallel working-register assignments (`copies: dst -> src`,
  /// `dst != src`) and fresh `SetPos` updates (`pendingSetPos`, disjoint from
  /// `copies.keys`) into a sequential `List<IrTagOp>`.
  ///
  /// Emits ALL `Copy` operations BEFORE ALL `SetPos` operations, breaking any
  /// copy cycles deterministically via one lazily allocated `_cycleTempReg`.
  List<IrTagOp> _lowerParallelAssign(
    Map<int, int> copies,
    List<int> pendingSetPos,
  ) {
    final ops = <IrTagOp>[];
    if (copies.isNotEmpty) {
      final rem = Map<int, int>.of(copies);
      final srcCount = <int, int>{};
      for (final src in rem.values) {
        srcCount[src] = (srcCount[src] ?? 0) + 1;
      }

      final ready = <int>[
        for (final dst in rem.keys)
          if ((srcCount[dst] ?? 0) == 0) dst,
      ]..sort();

      void emitCopy(int dst) {
        final src = rem.remove(dst)!;
        ops.add(IrTagOp.copy(dst: dst, src: src));
        final nextCount = srcCount[src]! - 1;
        srcCount[src] = nextCount;
        if (nextCount == 0 && rem.containsKey(src)) {
          ready.add(src);
        }
      }

      while (rem.isNotEmpty) {
        while (ready.isNotEmpty) {
          ready.sort();
          final dst = ready.removeAt(0);
          if (rem.containsKey(dst)) {
            emitCopy(dst);
          }
        }
        if (rem.isEmpty) break;

        // Remaining nodes form disjoint pure cycles (each has in-degree == 1
        // under strict bijection). Break deterministically at smallest `d`.
        final d = rem.keys.reduce((a, b) => a < b ? a : b);
        assert(srcCount[d] == 1);
        final tmp = _cycleTempReg ??= _nextWorkingReg++;
        ops.add(IrTagOp.copy(dst: tmp, src: d));

        final userDst = rem.entries.firstWhere((e) => e.value == d).key;
        rem[userDst] = tmp;
        srcCount[d] = 0;
        srcCount[tmp] = (srcCount[tmp] ?? 0) + 1;
        ready.add(d);
      }
    }

    if (pendingSetPos.isNotEmpty) {
      pendingSetPos.sort();
      for (var i = 0; i < pendingSetPos.length; i++) {
        ops.add(IrTagOp.setPos(pendingSetPos[i]));
      }
    }
    return ops;
  }

  /// Emits the acceptance tag command writing [ruleId]'s disjoint `OutRegs`
  /// (`[tagOffset, tagOffset + tagCount)`).
  int _emitFinalTagCmd(int ruleId, Int32List tvers, List<int> effThist) {
    final tagCount = _ruleTagCount[ruleId];
    if (tagCount == 0) return 0;

    final tagOffset = _ruleTagOffset[ruleId];
    final copyOps = <IrTagOp>[];
    final setOps = <IrTagOp>[];
    var effIdx = 0;

    for (var localTag = 0; localTag < tagCount; localTag++) {
      final outReg = tagOffset + localTag;
      if (effIdx < effThist.length && (effThist[effIdx] >>> 1) == localTag) {
        final isNeg = (effThist[effIdx] & 1) != 0;
        effIdx++;
        if (isNeg) {
          setOps.add(IrTagOp.setNeg(outReg));
        } else {
          setOps.add(IrTagOp.setPos(outReg));
        }
      } else {
        final v = tvers[localTag];
        if (v == _kNilVer) {
          // Explicitly clear any stale register value left by earlier fallback.
          setOps.add(IrTagOp.setNeg(outReg));
        } else {
          assert(
            v >= _outputRegisterCount,
            'Expected working register >= $_outputRegisterCount, got $v',
          );
          copyOps.add(IrTagOp.copy(dst: outReg, src: v));
        }
      }
    }

    final ops = <IrTagOp>[...copyOps, ...setOps];
    return _internTagCommand(ops);
  }

  int _internTagCommand(List<IrTagOp> ops) {
    if (ops.isEmpty) return 0;
    final key = _TagCmdKey(ops);
    final existing = _tagCmdByKey[key];
    if (existing != null) return existing;
    final id = _tagCommands.length;
    final immutableOps = List<IrTagOp>.unmodifiable(ops);
    _tagCommands.add(immutableOps);
    _tagCmdByKey[_TagCmdKey(immutableOps)] = id;
    return id;
  }
}

bool _int32ListEquals(Int32List a, Int32List b) {
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) return false;
  }
  return true;
}
