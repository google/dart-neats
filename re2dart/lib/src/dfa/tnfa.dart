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

import 'charset.dart';

// ---------------------------------------------------------------------------
// 5-Kind Immutable Thompson Tagged NFA States
// ---------------------------------------------------------------------------

/// Base sealed class for states in a 5-kind Thompson Tagged NFA ([Tnfa]).
///
/// Every state has a dense 0-based [id] matching its index in `Tnfa.states`.
/// Closure visitation stamps live externally in `determinize.dart`, keeping
/// [Tnfa] 100% externally immutable and re-entrant.
sealed class TnfaState {
  TnfaState(this.id);

  /// Dense 0-based state identifier matching `tnfa.states[id]`.
  final int id;
}

/// Consumes 1 UTF-16 code unit whose equivalence class is in [classes].
final class TnfaRan extends TnfaState {
  /// Creates a consuming range state matching any equivalence class in
  /// [classes] (sorted, deduplicated, non-empty, each in `1..K-1`).
  TnfaRan(
    super.id, {
    required this.classes,
    required this.out,
    Uint32List? classBitset,
  }) : assert(classes.isNotEmpty, 'TnfaRan requires at least one class'),
       _classBitset = classBitset;

  /// Strictly sorted, deduplicated, non-empty equivalence class IDs (`1..K-1`).
  final Int32List classes;

  /// Continuation state after consuming 1 matching code unit.
  final TnfaState out;

  /// Optional 32-bit word bitset allocated when `classes.length > 4` for O(1)
  /// membership checks. Uses `Uint32List` (32-bit words, never 64-bit `int`
  /// bitmasks) for full `dart2js` / `dart2wasm` portability.
  final Uint32List? _classBitset;

  /// Returns `true` if equivalence class [ec] is accepted by this state.
  bool matchesClass(int ec) {
    if (ec <= 0) return false;
    final bits = _classBitset;
    if (bits != null) {
      final word = ec >> 5;
      return word < bits.length && (bits[word] & (1 << (ec & 31))) != 0;
    }
    for (var i = 0; i < classes.length; i++) {
      final c = classes[i];
      if (c == ec) return true;
      if (c > ec) return false;
    }
    return false;
  }

  @override
  String toString() => 'TnfaRan(id: $id, classes: $classes, out: ${out.id})';
}

/// Ordered epsilon-fork: [out1] strictly dominates [out2] in DFS preorder.
final class TnfaAlt extends TnfaState {
  /// Creates an ordered epsilon-fork state.
  TnfaAlt(super.id, {TnfaState? out1, TnfaState? out2})
    : _out1 = out1,
      _out2 = out2;

  TnfaState? _out1;
  TnfaState? _out2;

  /// Higher-priority branch (explored first in leftmost DFS).
  TnfaState get out1 => _out1!;

  /// Lower-priority branch (explored second in leftmost DFS).
  TnfaState get out2 => _out2!;

  @override
  String toString() =>
      'TnfaAlt(id: $id, out1: ${_out1?.id}, out2: ${_out2?.id})';
}

/// Zero-width tag transition recording `SetPos(pos)` (`isNegative == false`) or
/// `SetNeg(-1)` capture reset (`isNegative == true`) for [tagId].
final class TnfaTag extends TnfaState {
  /// Creates a zero-width tag state.
  TnfaTag(
    super.id, {
    required this.tagId,
    required this.isNegative,
    required this.out,
  });

  /// Dense global tag ID (`0..tnfa.tagCount - 1`).
  final int tagId;

  /// `false` for `SetPos(pos)`; `true` for `SetNeg(-1)` capture clear.
  final bool isNegative;

  /// Continuation state after recording this tag.
  final TnfaState out;

  @override
  String toString() =>
      'TnfaTag(id: $id, tag: ${isNegative ? "-" : "+"}$tagId, out: ${out.id})';
}

/// Conditional zero-width assertion edge evaluated during TDFA closure.
final class TnfaAssert extends TnfaState {
  /// Creates a conditional assertion state.
  TnfaAssert(super.id, {required this.kind, required this.out});

  /// Kind of zero-width assertion.
  final LoweredAssertionKind kind;

  /// Continuation state when [kind] succeeds.
  final TnfaState out;

  @override
  String toString() =>
      'TnfaAssert(id: $id, kind: ${kind.name}, out: ${out.id})';
}

/// Terminal accepting state for 0-based [ruleId].
final class TnfaFin extends TnfaState {
  /// Creates an accepting state for [ruleId].
  TnfaFin(super.id, {required this.ruleId});

  /// 0-based rule index matching `tnfa.rules[ruleId]`.
  final int ruleId;

  @override
  String toString() => 'TnfaFin(id: $id, ruleId: $ruleId)';
}

// ---------------------------------------------------------------------------
// Tag & Rule Metadata
// ---------------------------------------------------------------------------

/// Role of a tag in [Tnfa.tags].
enum TnfaTagKind {
  /// Start UTF-16 offset of a capturing group.
  captureStart,

  /// End UTF-16 offset of a capturing group.
  captureEnd,

  /// `@matchEnd` offset for a rule containing a consuming trailing lookahead.
  matchEnd,
}

/// Metadata for a single dense tag ID in [Tnfa.tags].
@immutable
final class TnfaTagInfo {
  /// Creates a tag metadata entry.
  const TnfaTagInfo({
    required this.id,
    required this.ruleId,
    required this.kind,
    this.groupIndex,
    this.groupName,
  });

  /// Dense 0-based tag ID matching its index in [Tnfa.tags].
  final int id;

  /// Owning 0-based rule ID.
  final int ruleId;

  /// Tag role.
  final TnfaTagKind kind;

  /// 1-based capture group index (`null` for [TnfaTagKind.matchEnd]).
  final int? groupIndex;

  /// Optional capture group name (`null` for unnamed groups or `matchEnd`).
  final String? groupName;

  /// Whether this tag records `@matchEnd`.
  bool get isMatchEnd => kind == TnfaTagKind.matchEnd;

  /// Whether this tag records a capture start offset.
  bool get isCaptureStart => kind == TnfaTagKind.captureStart;

  /// Whether this tag records a capture end offset.
  bool get isCaptureEnd => kind == TnfaTagKind.captureEnd;

  @override
  String toString() =>
      'TnfaTagInfo(id: $id, ruleId: $ruleId, kind: ${kind.name}, '
      'group: $groupIndex, name: $groupName)';
}

/// Capture group tag allocation within a [TnfaRule].
@immutable
final class TnfaCaptureInfo {
  /// Creates a capture tag mapping.
  const TnfaCaptureInfo({
    required this.group,
    required this.name,
    required this.startTag,
    required this.endTag,
  });

  /// 1-based capture group index.
  final int group;

  /// Optional capture group name (`null` if unnamed).
  final String? name;

  /// Global tag ID recording capture start.
  final int startTag;

  /// Global tag ID recording capture end.
  final int endTag;

  @override
  String toString() =>
      'TnfaCaptureInfo(group: $group, name: $name, '
      'startTag: $startTag, endTag: $endTag)';
}

/// Compiled rule metadata within a [Tnfa].
///
/// All tags belonging to this rule occupy the contiguous global tag range
/// `[tagOffset, tagOffset + tagCount)` inside [Tnfa.tags].
@immutable
final class TnfaRule {
  /// Creates a TNFA rule metadata entry.
  TnfaRule({
    required this.id,
    required this.name,
    this.matchEndTag,
    required List<TnfaCaptureInfo> captures,
    required this.tagOffset,
    required this.tagCount,
    this.finStateId,
  }) : captures = List<TnfaCaptureInfo>.unmodifiable(captures);

  /// 0-based rule ID matching its position in [Tnfa.rules].
  final int id;

  /// Rule name.
  final String name;

  /// Optional global tag ID for `@matchEnd` (elided when no live lookahead
  /// consumes code units).
  final int? matchEndTag;

  /// Declared capturing groups sorted ascending `1..N`, including groups in
  /// dead or `{0}` branches.
  final List<TnfaCaptureInfo> captures;

  /// Starting global tag ID of this rule's contiguous tag slice in [Tnfa.tags].
  final int tagOffset;

  /// Number of contiguous tags owned by this rule (`2 * captures.length +
  /// (matchEndTag != null ? 1 : 0)`).
  final int tagCount;

  /// State ID of this rule's [TnfaFin], or `null` if structurally dead.
  final int? finStateId;

  @override
  String toString() =>
      'TnfaRule(id: $id, name: $name, matchEndTag: $matchEndTag, '
      'tagOffset: $tagOffset, tagCount: $tagCount, finStateId: $finStateId)';
}

/// Input rule pairing a 0-based [id], [name], and lowered UTF-16 AST [root].
@immutable
final class LoweredRule {
  /// Creates a lowered rule input for [buildScannerTnfa].
  const LoweredRule({
    required this.id,
    required this.name,
    required this.root,
  });

  /// 0-based rule index (must match its list position in `rules`).
  final int id;

  /// Rule name used in IR metadata and diagnostics.
  final String name;

  /// Lowered UTF-16 AST produced by [lowerRegexToUtf16].
  final LoweredNode root;
}

/// Externally immutable 5-kind Thompson Tagged NFA compiled from one or more
/// [LoweredRule]s over an [AlphabetPartition].
@immutable
final class Tnfa {
  /// Creates an immutable [Tnfa].
  Tnfa({
    required this.alphabet,
    required List<TnfaRule> rules,
    required List<TnfaTagInfo> tags,
    required List<TnfaState> states,
    required this.start,
    required List<TnfaState?> ruleStarts,
    required this.hasAnyAssertion,
    required this.hasLookbehindAssertion,
    required this.hasLookaheadAssertion,
    required this.hasStartOfInputOrLine,
    required this.hasMultiLineStart,
    required this.hasAsciiWordBoundary,
    required this.hasUnicodeIgnoreCaseWordBoundary,
    required this.hasLoneTrailSurrogateGuard,
  }) : rules = List<TnfaRule>.unmodifiable(rules),
       tags = List<TnfaTagInfo>.unmodifiable(tags),
       states = List<TnfaState>.unmodifiable(states),
       ruleStarts = List<TnfaState?>.unmodifiable(ruleStarts);

  /// Equivalence-class partition used by all [TnfaRan] states.
  final AlphabetPartition alphabet;

  /// Rule metadata indexed by `0..rules.length - 1`.
  final List<TnfaRule> rules;

  /// Global tag metadata table indexed by `0..tagCount - 1`.
  final List<TnfaTagInfo> tags;

  /// All TNFA states indexed by dense ID `0..states.length - 1`.
  final List<TnfaState> states;

  /// Right-nested [TnfaAlt] spine combining all live rule starts in priority
  /// order, or `null` if [rules] is empty or every rule is structurally dead.
  final TnfaState? start;

  /// Per-rule entry state (`ruleStarts[r]` is `null` iff rule `r` is dead).
  final List<TnfaState?> ruleStarts;

  /// Whether at least one live [TnfaAssert] exists in [states].
  final bool hasAnyAssertion;

  /// Whether any live lookbehind assertion (`startOfInput`, `startOfLine`,
  /// `notAfterLeadSurrogate`) exists in [states].
  final bool hasLookbehindAssertion;

  /// Whether any live lookahead or word-boundary assertion exists in [states].
  final bool hasLookaheadAssertion;

  /// Whether any live `startOfInput` or `startOfLine` assertion exists.
  final bool hasStartOfInputOrLine;

  /// Whether any live `startOfLine` assertion exists.
  final bool hasMultiLineStart;

  /// Whether any live ASCII `\b`/`\B` assertion exists.
  final bool hasAsciiWordBoundary;

  /// Whether any live `/iu` `\b`/`\B` assertion exists.
  final bool hasUnicodeIgnoreCaseWordBoundary;

  /// Whether any live `notAfterLeadSurrogate` assertion exists.
  final bool hasLoneTrailSurrogateGuard;

  /// Total number of global tags across all rules.
  int get tagCount => tags.length;
}

// ---------------------------------------------------------------------------
// Bottom-Up Node Properties & Dual-Exit TNFA Builder
// ---------------------------------------------------------------------------

final class _NodeProps {
  const _NodeProps({
    required this.isEmptyLanguage,
    required this.canMatchEmpty,
    required this.canConsume,
    required this.hasCaptures,
    required this.hasAssertions,
    required this.hasLookahead,
  });

  final bool isEmptyLanguage;
  final bool canMatchEmpty;
  final bool canConsume;
  final bool hasCaptures;
  final bool hasAssertions;
  final bool hasLookahead;

  bool get isPureEmpty =>
      !isEmptyLanguage &&
      !canConsume &&
      !hasCaptures &&
      !hasAssertions &&
      !hasLookahead;
}

/// Builds a 5-kind dual-exit Thompson Tagged NFA from lowered [rules] and
/// [alphabet], enforcing ECMA-262 §22.2.2.5.1 `RepeatMatcher` semantics, zero
/// epsilon-cycles, linear `O(k)` / `O(min)` dual-exit sizing, and strict
/// [maxTnfaStates] bounds.
///
/// Throws [RangeError] if [maxTnfaStates] `<= 0`.
/// Throws [ArgumentError] if rule IDs are not contiguous `0..rules.length - 1`.
/// Throws [ScannerCompileException] if TNFA state count exceeds [maxTnfaStates].
Tnfa buildScannerTnfa(
  List<LoweredRule> rules,
  AlphabetPartition alphabet, {
  int maxTnfaStates = 100000,
}) {
  if (maxTnfaStates <= 0) {
    throw RangeError.value(maxTnfaStates, 'maxTnfaStates', 'must be positive');
  }
  for (var i = 0; i < rules.length; i++) {
    if (rules[i].id != i) {
      throw ArgumentError(
        'LoweredRule at index $i has mismatched id ${rules[i].id}',
      );
    }
  }
  return _TnfaBuilder(rules, alphabet, maxTnfaStates).build();
}

final class _TnfaBuilder {
  _TnfaBuilder(this.rules, this.alphabet, this.maxTnfaStates)
    : _maxTotalAllocations = maxTnfaStates > 0x1FFFFFFF
          ? 0x3FFFFFFF
          : maxTnfaStates * 2;

  final List<LoweredRule> rules;
  final AlphabetPartition alphabet;
  final int maxTnfaStates;
  final int _maxTotalAllocations;

  final List<TnfaState> _states = <TnfaState>[];
  final List<TnfaTagInfo> _tags = <TnfaTagInfo>[];
  final Map<LoweredNode, _NodeProps> _propsCache =
      Map<LoweredNode, _NodeProps>.identity();
  final Map<LoweredUnitRange, Int32List> _ranClassesCache =
      Map<LoweredUnitRange, Int32List>.identity();
  final Map<LoweredNode, List<TnfaCaptureInfo>> _innerCapturesCache =
      Map<LoweredNode, List<TnfaCaptureInfo>>.identity();

  int _totalAllocations = 0;
  String? _currentRuleName;
  Map<int, TnfaCaptureInfo> _currentRuleCaptures =
      const <int, TnfaCaptureInfo>{};
  int? _ruleMatchEndTag;
  TnfaFin? _ruleFin;
  TnfaState? _ruleExit;
  bool _insideLookahead = false;

  Tnfa build() {
    final compiledRules = <TnfaRule>[];
    final ruleStarts = List<TnfaState?>.filled(rules.length, null);

    for (var i = 0; i < rules.length; i++) {
      final rule = rules[i];
      _currentRuleName = rule.name;
      _insideLookahead = false;
      _innerCapturesCache.clear();

      final tagOffset = _tags.length;

      // Step 1: Pre-scan the FULL LoweredNode AST before dead/{0} pruning so
      // every declared capture group 1..N is allocated contiguously for this rule.
      final captures = _prescanAndAllocateCaptures(rule.id, rule.root);
      _currentRuleCaptures = <int, TnfaCaptureInfo>{
        for (final c in captures) c.group: c,
      };

      // Step 1b: Validate lookahead placement across the FULL LoweredNode AST
      // (including dead LoweredNever branches and {0}/{1} quantifiers) before
      // any empty-language pruning.
      _validateLookaheadPlacement(
        rule.root,
        trailingAllowed: true,
        insideLookahead: false,
      );

      // Step 2: Memoized bottom-up node properties.
      final rootProps = _computeProps(rule.root);

      if (rootProps.isEmptyLanguage) {
        final tagCount = _tags.length - tagOffset;
        compiledRules.add(
          TnfaRule(
            id: rule.id,
            name: rule.name,
            matchEndTag: null,
            captures: captures,
            tagOffset: tagOffset,
            tagCount: tagCount,
            finStateId: null,
          ),
        );
        ruleStarts[i] = null;
        continue;
      }

      // Step 3: Option 2 trailing lookahead @matchEnd allocation & elision.
      int? matchEndTag;
      if (_hasLiveConsumingLookahead(rule.root)) {
        matchEndTag = _tags.length;
        _tags.add(
          TnfaTagInfo(
            id: matchEndTag,
            ruleId: rule.id,
            kind: TnfaTagKind.matchEnd,
          ),
        );
      }

      final tagCount = _tags.length - tagOffset;
      final fin = _addFin(rule.id);
      _ruleMatchEndTag = matchEndTag;
      _ruleFin = fin;

      // If this rule allocates matchEndTag and has at least one live branch
      // NOT ending in a LoweredLookahead (e.g. `foo(?=bar)|baz`), emit
      // `SetPos(matchEndTag)` on `_ruleExit` so every accepting path initializes
      // `regs[matchEndReg] >= start`.
      if (matchEndTag != null && !_allLivePathsEndInLookahead(rule.root)) {
        _ruleExit = _addTag(matchEndTag, isNegative: false, out: fin);
      } else {
        _ruleExit = fin;
      }

      final entry = _build(rule.root, _ruleExit, _ruleExit);
      ruleStarts[i] = entry;

      compiledRules.add(
        TnfaRule(
          id: rule.id,
          name: rule.name,
          matchEndTag: matchEndTag,
          captures: captures,
          tagOffset: tagOffset,
          tagCount: tagCount,
          finStateId: entry == null ? null : fin.id,
        ),
      );
    }

    // Combine non-null rule starts into a right-nested TnfaAlt spine in
    // declaration order (rule 0 highest priority).
    TnfaState? start;
    for (var i = ruleStarts.length - 1; i >= 0; i--) {
      _currentRuleName = rules[i].name;
      start = _combineAlt(ruleStarts[i], start);
    }

    // Compute assertion summary flags directly over final emitted states so
    // rolled-back or pruned subtrees never leave stale flags.
    var hasAnyAssertion = false;
    var hasLookbehindAssertion = false;
    var hasLookaheadAssertion = false;
    var hasStartOfInputOrLine = false;
    var hasMultiLineStart = false;
    var hasAsciiWordBoundary = false;
    var hasUnicodeIgnoreCaseWordBoundary = false;
    var hasLoneTrailSurrogateGuard = false;

    for (final state in _states) {
      if (state is TnfaAssert) {
        hasAnyAssertion = true;
        switch (state.kind) {
          case LoweredAssertionKind.startOfInput:
            hasLookbehindAssertion = true;
            hasStartOfInputOrLine = true;
          case LoweredAssertionKind.startOfLine:
            hasLookbehindAssertion = true;
            hasStartOfInputOrLine = true;
            hasMultiLineStart = true;
          case LoweredAssertionKind.notAfterLeadSurrogate:
            hasLookbehindAssertion = true;
            hasLoneTrailSurrogateGuard = true;
          case LoweredAssertionKind.endOfInput:
          case LoweredAssertionKind.endOfLine:
          case LoweredAssertionKind.notTrailSurrogate:
            hasLookaheadAssertion = true;
          case LoweredAssertionKind.wordBoundaryAscii:
          case LoweredAssertionKind.nonWordBoundaryAscii:
            hasLookaheadAssertion = true;
            hasAsciiWordBoundary = true;
          case LoweredAssertionKind.wordBoundaryUnicodeIgnoreCase:
          case LoweredAssertionKind.nonWordBoundaryUnicodeIgnoreCase:
            hasLookaheadAssertion = true;
            hasUnicodeIgnoreCaseWordBoundary = true;
        }
      }
    }

    return Tnfa(
      alphabet: alphabet,
      rules: compiledRules,
      tags: _tags,
      states: _states,
      start: start,
      ruleStarts: ruleStarts,
      hasAnyAssertion: hasAnyAssertion,
      hasLookbehindAssertion: hasLookbehindAssertion,
      hasLookaheadAssertion: hasLookaheadAssertion,
      hasStartOfInputOrLine: hasStartOfInputOrLine,
      hasMultiLineStart: hasMultiLineStart,
      hasAsciiWordBoundary: hasAsciiWordBoundary,
      hasUnicodeIgnoreCaseWordBoundary: hasUnicodeIgnoreCaseWordBoundary,
      hasLoneTrailSurrogateGuard: hasLoneTrailSurrogateGuard,
    );
  }

  List<TnfaCaptureInfo> _prescanAndAllocateCaptures(
    int ruleId,
    LoweredNode root,
  ) {
    final found = <int, String?>{};
    final stack = <LoweredNode>[root];
    while (stack.isNotEmpty) {
      final node = stack.removeLast();
      switch (node) {
        case LoweredEmpty() ||
            LoweredNever() ||
            LoweredUnitRange() ||
            LoweredAssertion():
          break;
        case LoweredSequence(:final children):
          for (var i = children.length - 1; i >= 0; i--) {
            stack.add(children[i]);
          }
        case LoweredAlternation(:final alternatives):
          for (var i = alternatives.length - 1; i >= 0; i--) {
            stack.add(alternatives[i]);
          }
        case LoweredQuantifier(:final body):
          stack.add(body);
        case LoweredLookahead(:final body):
          stack.add(body);
        case LoweredCapture(:final index, :final name, :final body):
          if (found.containsKey(index)) {
            if (found[index] != name) {
              throw ArgumentError(
                'Conflicting capture names for group $index: '
                '${found[index]} vs $name',
              );
            }
          } else {
            found[index] = name;
          }
          stack.add(body);
      }
    }

    if (found.isEmpty) {
      return const <TnfaCaptureInfo>[];
    }
    final indices = found.keys.toList(growable: false)..sort();
    final captures = <TnfaCaptureInfo>[];
    for (final group in indices) {
      final name = found[group];
      final startTag = _tags.length;
      _tags.add(
        TnfaTagInfo(
          id: startTag,
          ruleId: ruleId,
          kind: TnfaTagKind.captureStart,
          groupIndex: group,
          groupName: name,
        ),
      );
      final endTag = _tags.length;
      _tags.add(
        TnfaTagInfo(
          id: endTag,
          ruleId: ruleId,
          kind: TnfaTagKind.captureEnd,
          groupIndex: group,
          groupName: name,
        ),
      );
      captures.add(
        TnfaCaptureInfo(
          group: group,
          name: name,
          startTag: startTag,
          endTag: endTag,
        ),
      );
    }
    return captures;
  }

  void _validateLookaheadPlacement(
    LoweredNode node, {
    required bool trailingAllowed,
    required bool insideLookahead,
  }) {
    switch (node) {
      case LoweredEmpty() ||
          LoweredNever() ||
          LoweredUnitRange() ||
          LoweredAssertion():
        return;
      case LoweredAlternation(:final alternatives):
        for (final alt in alternatives) {
          _validateLookaheadPlacement(
            alt,
            trailingAllowed: trailingAllowed,
            insideLookahead: insideLookahead,
          );
        }
      case LoweredSequence(:final children):
        for (var i = 0; i < children.length; i++) {
          final isLast = i == children.length - 1;
          _validateLookaheadPlacement(
            children[i],
            trailingAllowed: trailingAllowed && isLast,
            insideLookahead: insideLookahead,
          );
        }
      case LoweredQuantifier(:final body):
        _validateLookaheadPlacement(
          body,
          trailingAllowed: false,
          insideLookahead: insideLookahead,
        );
      case LoweredCapture(:final body):
        _validateLookaheadPlacement(
          body,
          trailingAllowed: false,
          insideLookahead: insideLookahead,
        );
      case LoweredLookahead(:final body):
        if (insideLookahead) {
          throw ScannerCompileException(
            'Nested lookahead is not supported',
            ruleName: _currentRuleName,
          );
        }
        if (!trailingAllowed) {
          throw ScannerCompileException(
            'Lookahead is only supported in trailing rule position',
            ruleName: _currentRuleName,
          );
        }
        _validateLookaheadPlacement(
          body,
          trailingAllowed: false,
          insideLookahead: true,
        );
    }
  }

  _NodeProps _computeProps(LoweredNode node) {
    final cached = _propsCache[node];
    if (cached != null) return cached;

    final _NodeProps result;
    switch (node) {
      case LoweredNever():
        result = const _NodeProps(
          isEmptyLanguage: true,
          canMatchEmpty: false,
          canConsume: false,
          hasCaptures: false,
          hasAssertions: false,
          hasLookahead: false,
        );

      case LoweredEmpty():
        result = const _NodeProps(
          isEmptyLanguage: false,
          canMatchEmpty: true,
          canConsume: false,
          hasCaptures: false,
          hasAssertions: false,
          hasLookahead: false,
        );

      case LoweredUnitRange(:final ranges):
        final cls = Int32List.fromList(alphabet.classesForRanges(ranges));
        _ranClassesCache[node] = cls;
        result = _NodeProps(
          isEmptyLanguage: cls.isEmpty,
          canMatchEmpty: false,
          canConsume: cls.isNotEmpty,
          hasCaptures: false,
          hasAssertions: false,
          hasLookahead: false,
        );

      case LoweredAssertion():
        result = const _NodeProps(
          isEmptyLanguage: false,
          canMatchEmpty: true,
          canConsume: false,
          hasCaptures: false,
          hasAssertions: true,
          hasLookahead: false,
        );

      case LoweredSequence(:final children):
        var isEmptyLang = false;
        var canMatchEmpty = true;
        var anyConsume = false;
        var hasCaps = false;
        var hasAsserts = false;
        var hasLa = false;
        for (final child in children) {
          final p = _computeProps(child);
          if (p.isEmptyLanguage) isEmptyLang = true;
          if (!p.canMatchEmpty) canMatchEmpty = false;
          if (p.canConsume) anyConsume = true;
          if (p.hasCaptures) hasCaps = true;
          if (p.hasAssertions) hasAsserts = true;
          if (p.hasLookahead) hasLa = true;
        }
        result = _NodeProps(
          isEmptyLanguage: isEmptyLang,
          canMatchEmpty: !isEmptyLang && canMatchEmpty,
          canConsume: !isEmptyLang && anyConsume,
          hasCaptures: hasCaps,
          hasAssertions: hasAsserts,
          hasLookahead: hasLa,
        );

      case LoweredAlternation(:final alternatives):
        var isEmptyLang = true;
        var canMatchEmpty = false;
        var canConsume = false;
        var hasCaps = false;
        var hasAsserts = false;
        var hasLa = false;
        for (final alt in alternatives) {
          final p = _computeProps(alt);
          if (!p.isEmptyLanguage) isEmptyLang = false;
          if (p.canMatchEmpty) canMatchEmpty = true;
          if (p.canConsume) canConsume = true;
          if (p.hasCaptures) hasCaps = true;
          if (p.hasAssertions) hasAsserts = true;
          if (p.hasLookahead) hasLa = true;
        }
        result = _NodeProps(
          isEmptyLanguage: isEmptyLang,
          canMatchEmpty: canMatchEmpty,
          canConsume: canConsume,
          hasCaptures: hasCaps,
          hasAssertions: hasAsserts,
          hasLookahead: hasLa,
        );

      case LoweredCapture(:final body):
        final p = _computeProps(body);
        result = _NodeProps(
          isEmptyLanguage: p.isEmptyLanguage,
          canMatchEmpty: p.canMatchEmpty,
          canConsume: p.canConsume,
          hasCaptures: true,
          hasAssertions: p.hasAssertions,
          hasLookahead: p.hasLookahead,
        );

      case LoweredQuantifier(:final body, :final min, :final max):
        final p = _computeProps(body);
        final isEmptyLang = min > 0 && p.isEmptyLanguage;
        result = _NodeProps(
          isEmptyLanguage: isEmptyLang,
          canMatchEmpty: !isEmptyLang && (min == 0 || p.canMatchEmpty),
          canConsume: max != 0 && !isEmptyLang && p.canConsume,
          hasCaptures: max != 0 && p.hasCaptures,
          hasAssertions: max != 0 && p.hasAssertions,
          hasLookahead: p.hasLookahead,
        );

      case LoweredLookahead(:final body):
        final p = _computeProps(body);
        result = _NodeProps(
          isEmptyLanguage: p.isEmptyLanguage,
          canMatchEmpty: p.canMatchEmpty,
          canConsume: p.canConsume,
          hasCaptures: p.hasCaptures,
          hasAssertions: p.hasAssertions,
          hasLookahead: true,
        );
    }

    _propsCache[node] = result;
    return result;
  }

  _NodeProps _props(LoweredNode node) => _propsCache[node]!;

  bool _hasLiveConsumingLookahead(LoweredNode node) {
    if (_props(node).isEmptyLanguage) return false;
    switch (node) {
      case LoweredLookahead(:final body):
        return _props(body).canConsume;
      case LoweredSequence(:final children):
        for (final child in children) {
          if (_hasLiveConsumingLookahead(child)) return true;
        }
        return false;
      case LoweredAlternation(:final alternatives):
        for (final alt in alternatives) {
          if (_hasLiveConsumingLookahead(alt)) return true;
        }
        return false;
      case LoweredCapture(:final body):
        return _hasLiveConsumingLookahead(body);
      case LoweredQuantifier(:final body, :final max):
        return max != 0 && _hasLiveConsumingLookahead(body);
      case LoweredEmpty() ||
          LoweredNever() ||
          LoweredUnitRange() ||
          LoweredAssertion():
        return false;
    }
  }

  bool _allLivePathsEndInLookahead(LoweredNode node) {
    assert(!_props(node).isEmptyLanguage);
    switch (node) {
      case LoweredLookahead():
        return true;
      case LoweredSequence(:final children):
        return children.isNotEmpty &&
            _allLivePathsEndInLookahead(children.last);
      case LoweredAlternation(:final alternatives):
        var sawLive = false;
        for (final alt in alternatives) {
          if (_props(alt).isEmptyLanguage) continue;
          sawLive = true;
          if (!_allLivePathsEndInLookahead(alt)) return false;
        }
        return sawLive;
      case LoweredEmpty() ||
          LoweredNever() ||
          LoweredUnitRange() ||
          LoweredAssertion() ||
          LoweredCapture() ||
          LoweredQuantifier():
        return false;
    }
  }

  List<TnfaCaptureInfo> _collectInnerCaptures(LoweredNode root) {
    final cached = _innerCapturesCache[root];
    if (cached != null) return cached;

    final seen = <int>{};
    final stack = <LoweredNode>[root];
    while (stack.isNotEmpty) {
      final node = stack.removeLast();
      if (_props(node).isEmptyLanguage) continue;
      switch (node) {
        case LoweredEmpty() ||
            LoweredNever() ||
            LoweredUnitRange() ||
            LoweredAssertion():
          break;
        case LoweredSequence(:final children):
          for (var i = children.length - 1; i >= 0; i--) {
            stack.add(children[i]);
          }
        case LoweredAlternation(:final alternatives):
          for (var i = alternatives.length - 1; i >= 0; i--) {
            stack.add(alternatives[i]);
          }
        case LoweredQuantifier(:final body, :final max):
          if (max != 0) {
            stack.add(body);
          }
        case LoweredLookahead(:final body):
          stack.add(body);
        case LoweredCapture(:final index, :final body):
          seen.add(index);
          stack.add(body);
      }
    }

    if (seen.isEmpty) {
      const empty = <TnfaCaptureInfo>[];
      _innerCapturesCache[root] = empty;
      return empty;
    }
    final sorted = seen.toList(growable: false)..sort();
    final result = List<TnfaCaptureInfo>.unmodifiable(<TnfaCaptureInfo>[
      for (final g in sorted) _currentRuleCaptures[g]!,
    ]);
    _innerCapturesCache[root] = result;
    return result;
  }

  // -------------------------------------------------------------------------
  // State Allocation & maxTnfaStates Guard
  // -------------------------------------------------------------------------

  T _addState<T extends TnfaState>(T Function(int id) create) {
    if (_states.length >= maxTnfaStates ||
        _totalAllocations >= _maxTotalAllocations) {
      throw ScannerCompileException(
        'TNFA state limit exceeded (max $maxTnfaStates states)',
        ruleName: _currentRuleName,
      );
    }
    final state = create(_states.length);
    _states.add(state);
    _totalAllocations++;
    return state;
  }

  TnfaRan _addRan(Int32List classes, {required TnfaState out}) {
    Uint32List? bitset;
    if (classes.length > 4) {
      final maxEc = classes[classes.length - 1];
      bitset = Uint32List((maxEc >> 5) + 1);
      for (var i = 0; i < classes.length; i++) {
        final ec = classes[i];
        bitset[ec >> 5] |= 1 << (ec & 31);
      }
    }
    return _addState(
      (id) => TnfaRan(id, classes: classes, out: out, classBitset: bitset),
    );
  }

  TnfaAlt _addAlt({required TnfaState out1, required TnfaState out2}) =>
      _addState((id) => TnfaAlt(id, out1: out1, out2: out2));

  TnfaAlt _addAltPlaceholder() => _addState(TnfaAlt.new);

  TnfaTag _addTag(
    int tagId, {
    required bool isNegative,
    required TnfaState out,
  }) => _addState(
    (id) => TnfaTag(id, tagId: tagId, isNegative: isNegative, out: out),
  );

  TnfaAssert _addAssert(LoweredAssertionKind kind, {required TnfaState out}) =>
      _addState((id) => TnfaAssert(id, kind: kind, out: out));

  TnfaFin _addFin(int ruleId) => _addState((id) => TnfaFin(id, ruleId: ruleId));

  TnfaState? _combineAlt(TnfaState? a, TnfaState? b) {
    if (a == null) return b;
    if (b == null) return a;
    return _addAlt(out1: a, out2: b);
  }

  TnfaState? _clearGroups(List<TnfaCaptureInfo> groups, TnfaState? target) {
    if (target == null || groups.isEmpty) return target;
    var cur = target;
    // Prepend SetNeg(endTag) then SetNeg(startTag) for every inner group.
    for (var i = groups.length - 1; i >= 0; i--) {
      final g = groups[i];
      cur = _addTag(g.endTag, isNegative: true, out: cur);
      cur = _addTag(g.startTag, isNegative: true, out: cur);
    }
    return cur;
  }

  // -------------------------------------------------------------------------
  // Linear O(k) Dual-Exit Thompson Construction
  // -------------------------------------------------------------------------

  /// Compiles [node] with advancing exit [exitAdv] (reached when [node]
  /// consumes `>= 1` UTF-16 code unit) and empty exit [exitEmp] (reached when
  /// [node] consumes `0` code units; `null` rejects 0-unit matches).
  ///
  /// Invariant: `exitAdv == null ==> exitEmp == null`.
  TnfaState? _build(LoweredNode node, TnfaState? exitAdv, TnfaState? exitEmp) {
    assert(exitAdv != null || exitEmp == null);
    if (exitAdv == null) return null;

    final props = _props(node);
    if (props.isEmptyLanguage) return null;

    switch (node) {
      case LoweredNever():
        return null;

      case LoweredEmpty():
        return exitEmp;

      case LoweredUnitRange():
        final classes = _ranClassesCache[node]!;
        if (classes.isEmpty) return null;
        return _addRan(classes, out: exitAdv);

      case LoweredAssertion(:final kind):
        if (exitEmp == null) return null;
        return _addAssert(kind, out: exitEmp);

      case LoweredAlternation(:final alternatives):
        TnfaState? acc;
        for (var i = alternatives.length - 1; i >= 0; i--) {
          final branch = _build(alternatives[i], exitAdv, exitEmp);
          acc = _combineAlt(branch, acc);
        }
        return acc;

      case LoweredSequence(:final children):
        if (children.isEmpty) return exitEmp;
        if (children.length == 1) {
          return _build(children[0], exitAdv, exitEmp);
        }

        // Strict O(k) iterative right-to-left dual-track threading.
        // prefixNullable[i] is true iff children[0..i-1] all canMatchEmpty,
        // which holds iff i <= lastNullablePrefix.
        final n = children.length;
        var lastNullablePrefix = 0;
        while (lastNullablePrefix < n - 1 &&
            _props(children[lastNullablePrefix]).canMatchEmpty) {
          lastNullablePrefix++;
        }

        TnfaState? curAdv = exitAdv;
        var curEmp = exitEmp;
        for (var i = n - 1; i >= 1; i--) {
          final child = children[i];
          if (identical(curAdv, curEmp)) {
            final built = _build(child, curAdv, curAdv);
            curAdv = built;
            curEmp = built;
          } else {
            final nextAdv = _build(child, curAdv, curAdv);
            final nextEmp = i <= lastNullablePrefix
                ? _build(child, curAdv, curEmp)
                : null;
            curAdv = nextAdv;
            curEmp = nextEmp;
          }
          if (curAdv == null && curEmp == null) return null;
        }
        return _build(children[0], curAdv, curEmp);

      case LoweredCapture(:final index, :final body):
        final cap = _currentRuleCaptures[index]!;
        final savedLen = _states.length;
        final endAdv = _addTag(cap.endTag, isNegative: false, out: exitAdv);
        final endEmp = exitEmp == null
            ? null
            : (identical(exitAdv, exitEmp)
                  ? endAdv
                  : _addTag(cap.endTag, isNegative: false, out: exitEmp));
        final inner = _build(body, endAdv, endEmp);
        if (inner == null) {
          _states.length = savedLen;
          return null;
        }
        return _addTag(cap.startTag, isNegative: false, out: inner);

      case LoweredQuantifier(
        :final body,
        :final min,
        :final max,
        :final greedy,
      ):
        return _buildQuantifier(
          body,
          min: min,
          max: max,
          greedy: greedy,
          exitAdv: exitAdv,
          exitEmp: exitEmp,
        );

      case LoweredLookahead(:final body):
        if (_insideLookahead) {
          throw ScannerCompileException(
            'Nested lookahead is not supported',
            ruleName: _currentRuleName,
          );
        }
        if (!identical(exitAdv, _ruleExit) || !identical(exitEmp, _ruleExit)) {
          throw ScannerCompileException(
            'Lookahead is only supported in trailing rule position',
            ruleName: _currentRuleName,
          );
        }
        // Bypass _ruleExit's trailing matchEndTag so matchEndTag is recorded
        // BEFORE `body` and never overwritten AFTER `body` finishes.
        final target = _ruleMatchEndTag != null ? _ruleFin! : exitAdv;
        _insideLookahead = true;
        final TnfaState? laEntry;
        try {
          laEntry = _build(body, target, target);
        } finally {
          _insideLookahead = false;
        }
        if (laEntry == null) return null;
        if (_ruleMatchEndTag == null) return laEntry;
        return _addTag(_ruleMatchEndTag!, isNegative: false, out: laEntry);
    }
  }

  TnfaState? _buildQuantifier(
    LoweredNode body, {
    required int min,
    required int? max,
    required bool greedy,
    required TnfaState exitAdv,
    required TnfaState? exitEmp,
  }) {
    final bProps = _props(body);

    // Defensively reject a lookahead nested inside any quantifier (including
    // max == 0 and min == 1 && max == 1) when buildScannerTnfa is called
    // directly.
    if (bProps.hasLookahead) {
      throw ScannerCompileException(
        'Lookahead is only supported in trailing rule position',
        ruleName: _currentRuleName,
      );
    }

    // 1. Zero repetition `e{0}`.
    if (max == 0) {
      return exitEmp;
    }

    // 2. Exact single repetition `e{1}`.
    if (min == 1 && max == 1) {
      return _build(body, exitAdv, exitEmp);
    }

    // 3. Pure-empty body short-circuit: defeats zero-state nested hangs like
    //    `(?:(?:(?:(?:){10}){10}){10}){10}` in O(1).
    if (bProps.isPureEmpty) {
      return exitEmp;
    }

    // 3b. Zero-width capturing / assertion body short-circuit:
    //     When `!bProps.canConsume` (and no lookahead), every iteration runs at
    //     the exact same `(pos, atStart, prevKind, ec)` with identical
    //     assertion results, and every mandatory iteration > 0 clears inner
    //     captures before re-evaluating `body`. Per ECMA-262 §22.2.2.5.1
    //     RepeatMatcher, optional iterations fail the zero-width progress
    //     guard, and `min >= 1` mandatory iterations are equivalent to a single
    //     execution of `body`. This collapses `((((?:){10}){10}){10}){10}`,
    //     `(()){50000}`, and `(\b){50000}` to O(|AST|) states.
    if (!bProps.canConsume) {
      return min == 0 ? exitEmp : _build(body, exitAdv, exitEmp);
    }

    final innerGroups = _collectInnerCaptures(body);

    // 4. Build the optional/unbounded tail `(curAdv, curEmp)`.
    TnfaState? curAdv;
    TnfaState? curEmp;

    if (max == min) {
      // Case 4a: Exact bounded repetition `e{min}`.
      curAdv = exitAdv;
      curEmp = exitEmp;
    } else if (max != null) {
      // Case 4b: Finite optional suffix `e{min, max}` (`extra = max - min > 0`).
      final extra = max - min;
      var optAdv = exitAdv;
      TnfaState? lastTake;
      for (var step = 1; step <= extra; step++) {
        // Pass exitEmp = null to reject 0-unit optional iterations per
        // ECMA-262 §22.2.2.5.1 RepeatMatcher.
        final iterBody = _build(body, optAdv, null);
        if (iterBody == null) {
          lastTake = null;
          break;
        }
        // Clear inner captures ONLY on `take`, and only when this optional
        // step can execute as iteration >= 2 (`min > 0` or `step < extra`).
        final needsClear = min > 0 || step < extra;
        final take = needsClear
            ? _clearGroups(innerGroups, iterBody)!
            : iterBody;
        lastTake = take;
        if (step < extra || min > 0 || identical(exitAdv, exitEmp)) {
          optAdv = greedy
              ? _combineAlt(take, exitAdv)!
              : _combineAlt(exitAdv, take)!;
        }
      }
      if (lastTake == null) {
        curAdv = exitAdv;
        curEmp = exitEmp;
      } else {
        curAdv = optAdv;
        curEmp = identical(exitAdv, exitEmp)
            ? optAdv
            : (greedy
                  ? _combineAlt(lastTake, exitEmp)
                  : _combineAlt(exitEmp, lastTake));
      }
    } else {
      // Case 4c: Unbounded tail (`max == null`: `e*`, `e+`, `e{min,}`).
      final savedLen = _states.length;
      final loop = _addAltPlaceholder();
      // Passing exitEmp = null into `body` guarantees ZERO epsilon-cycles!
      final iterBody = _build(body, loop, null);
      if (iterBody == null) {
        _states.length = savedLen;
        curAdv = exitAdv;
        curEmp = exitEmp;
      } else {
        // Always clear transitive innerGroups on `take` (shared loop body).
        final take = _clearGroups(innerGroups, iterBody)!;
        if (greedy) {
          loop._out1 = take;
          loop._out2 = exitAdv;
        } else {
          loop._out1 = exitAdv;
          loop._out2 = take;
        }
        curAdv = loop;
        curEmp = identical(exitAdv, exitEmp)
            ? loop
            : (greedy
                  ? _combineAlt(take, exitEmp)
                  : _combineAlt(exitEmp, take));
      }
    }

    // 5. Prepend mandatory prefix (`min > 0`) via linear O(min) right-to-left
    //    dual-exit threading.
    final bodyNullable = bProps.canMatchEmpty;
    for (var i = min - 1; i >= 0; i--) {
      final needsClear = i > 0; // Iteration 0 already has innerGroups == -1.
      if (identical(curAdv, curEmp)) {
        final built = _build(body, curAdv, curAdv);
        final wrapped = needsClear ? _clearGroups(innerGroups, built) : built;
        curAdv = wrapped;
        curEmp = wrapped;
      } else if (i == 0) {
        curEmp = _build(body, curAdv, curEmp);
      } else {
        final nextAdvRaw = _build(body, curAdv, curAdv);
        final nextAdv = needsClear
            ? _clearGroups(innerGroups, nextAdvRaw)
            : nextAdvRaw;
        final nextEmpRaw = bodyNullable ? _build(body, curAdv, curEmp) : null;
        final nextEmp = needsClear
            ? _clearGroups(innerGroups, nextEmpRaw)
            : nextEmpRaw;
        curAdv = nextAdv;
        curEmp = nextEmp;
      }
      if (curAdv == null && curEmp == null) return null;
    }
    return curEmp;
  }
}
