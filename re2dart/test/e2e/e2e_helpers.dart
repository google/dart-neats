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

/// Opaque-box E2E test harness for `package:re2dart`.
///
/// Imports only standard Dart SDK libraries (`dart:convert`, `dart:io`),
/// `package:path`, `package:source_span`, and `package:test`, with zero
/// dependency on `package:re2dart`.
library;

import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:source_span/source_span.dart';
import 'package:test/test.dart';

// ---------------------------------------------------------------------------
// 1. E2eIrMatch
// ---------------------------------------------------------------------------

/// Result of executing a canonical `re2dart-ir` v1 JSON scanner at an offset.
final class E2eIrMatch {
  /// Creates an immutable IR match result.
  const E2eIrMatch({
    required this.ruleId,
    required this.start,
    required this.end,
    this.captures = const [],
    this.namedCaptures = const {},
  });

  /// Zero-based index of the matched rule in `ir.rules`.
  final int ruleId;

  /// Inclusive UTF-16 code-unit start offset of the match.
  final int start;

  /// Exclusive UTF-16 code-unit end offset of the match.
  final int end;

  /// Zero-indexed list for 1-based capture groups `1..N`.
  ///
  /// Each entry is `null` if unmatched, or `(start, end)` UTF-16 offsets
  /// (where `start == end` represents an empty matched capture `""`).
  final List<(int, int)?> captures;

  /// Named capture spans (`name -> (start, end)?`).
  ///
  /// Every named capture group declared on the winning rule is present as a
  /// key, mapped to `null` when unmatched.
  final Map<String, (int, int)?> namedCaptures;

  /// Returns the matched substring of [input].
  String text(String input) => input.substring(start, end);

  /// Returns the captured substring for [oneBasedGroup] (`1..captures.length`),
  /// or `null` if the group did not participate in the match.
  String? captureText(String input, int oneBasedGroup) {
    RangeError.checkValueInInterval(
      oneBasedGroup,
      1,
      captures.length,
      'oneBasedGroup',
    );
    final span = captures[oneBasedGroup - 1];
    return span == null ? null : input.substring(span.$1, span.$2);
  }

  /// Returns the captured substring for named group [name], or `null` if
  /// unmatched. Throws [ArgumentError] if [name] is not a declared group key.
  String? namedCaptureText(String input, String name) {
    if (!namedCaptures.containsKey(name)) {
      throw ArgumentError.value(name, 'name', 'Unknown capture group name');
    }
    final span = namedCaptures[name];
    return span == null ? null : input.substring(span.$1, span.$2);
  }

  @override
  bool operator ==(Object other) {
    if (identical(this, other)) return true;
    if (other is! E2eIrMatch) return false;
    if (ruleId != other.ruleId || start != other.start || end != other.end) {
      return false;
    }
    if (captures.length != other.captures.length) return false;
    for (var i = 0; i < captures.length; i++) {
      if (captures[i] != other.captures[i]) return false;
    }
    if (namedCaptures.length != other.namedCaptures.length) return false;
    for (final entry in namedCaptures.entries) {
      if (!other.namedCaptures.containsKey(entry.key) ||
          other.namedCaptures[entry.key] != entry.value) {
        return false;
      }
    }
    return true;
  }

  @override
  int get hashCode => Object.hash(
    ruleId,
    start,
    end,
    Object.hashAll(captures),
    Object.hashAllUnordered(
      namedCaptures.entries.map((e) => Object.hash(e.key, e.value)),
    ),
  );

  @override
  String toString() =>
      'E2eIrMatch(ruleId: $ruleId, start: $start, end: $end, '
      'captures: $captures, namedCaptures: $namedCaptures)';
}

// ---------------------------------------------------------------------------
// 2. Reference JSON IR Interpreter (re2dart-ir v1)
// ---------------------------------------------------------------------------

bool _isLeadSurrogate(int cu) => cu >= 0xD800 && cu <= 0xDBFF;

bool _isTrailSurrogate(int cu) => cu >= 0xDC00 && cu <= 0xDFFF;

bool _isLineTerminator(int cu) =>
    cu == 0x000A || cu == 0x000D || cu == 0x2028 || cu == 0x2029;

bool _isWordUnit(int cu, {required bool unicodeIgnoreCaseWordBoundary}) =>
    (cu >= 0x0030 && cu <= 0x0039) ||
    (cu >= 0x0041 && cu <= 0x005A) ||
    cu == 0x005F ||
    (cu >= 0x0061 && cu <= 0x007A) ||
    (unicodeIgnoreCaseWordBoundary && (cu == 0x017F || cu == 0x212A));

enum _TagOpKind { setPos, setNeg, copy }

final class _IrAlphabetRange {
  const _IrAlphabetRange({
    required this.start,
    required this.end,
    required this.classId,
  });

  final int start;
  final int end;
  final int classId;
}

final class _IrCapture {
  const _IrCapture({
    required this.group,
    required this.name,
    required this.startReg,
    required this.endReg,
  });

  final int group;
  final String? name;
  final int startReg;
  final int endReg;
}

final class _IrRule {
  const _IrRule({
    required this.id,
    required this.name,
    required this.matchEndReg,
    required this.captures,
    required this.maxGroup,
  });

  final int id;
  final String name;
  final int? matchEndReg;
  final List<_IrCapture> captures;
  final int maxGroup;
}

final class _IrStartStates {
  const _IrStartStates({
    required this.startOfInput,
    required this.afterLineTerminator,
    required this.afterWord,
    required this.afterLeadSurrogate,
    required this.afterNonWord,
  });

  final int startOfInput;
  final int afterLineTerminator;
  final int afterWord;
  final int afterLeadSurrogate;
  final int afterNonWord;
}

final class _IrTagOp {
  const _IrTagOp({required this.kind, required this.dst, this.src = -1});

  final _TagOpKind kind;
  final int dst;
  final int src;
}

final class _IrTransition {
  const _IrTransition({
    required this.classId,
    required this.to,
    required this.tagCmd,
    required this.lookaheadAcceptRule,
    required this.lookaheadTagCmd,
  });

  final int classId;
  final int? to;
  final int tagCmd;
  final int? lookaheadAcceptRule;
  final int lookaheadTagCmd;
}

final class _IrState {
  const _IrState({
    required this.id,
    required this.acceptRule,
    required this.finalTagCmd,
    required this.eofAcceptRule,
    required this.eofTagCmd,
    required this.saveMarker,
    required this.transitions,
  });

  final int id;
  final int? acceptRule;
  final int finalTagCmd;
  final int? eofAcceptRule;
  final int eofTagCmd;
  final bool saveMarker;
  final Map<int, _IrTransition> transitions;
}

final class _ParsedIr {
  const _ParsedIr({
    required this.unicode,
    required this.unicodeIgnoreCaseWordBoundary,
    required this.matchPolicy,
    required this.ranges,
    required this.registerCount,
    required this.rules,
    required this.hasAnyMatchEndReg,
    required this.startStates,
    required this.tagCommands,
    required this.states,
  });

  factory _ParsedIr.fromJson(Map<String, Object?> json) {
    final format = _requireString(json, 'format');
    if (format != 're2dart-ir') {
      throw FormatException('Expected format "re2dart-ir", got "$format"');
    }
    final version = _requireInt(json, 'version');
    if (version != 1) {
      throw FormatException('Expected version 1, got $version');
    }

    final unicode = _requireBool(json, 'unicode');
    final iuWordBoundary = _optionalBool(
      json,
      'unicodeIgnoreCaseWordBoundary',
      defaultValue: false,
    );
    final matchPolicy = _requireString(json, 'matchPolicy');
    if (matchPolicy != 'longestMatch' && matchPolicy != 'leftmostFirst') {
      throw FormatException('Unknown matchPolicy: $matchPolicy');
    }

    final alphabet = _requireMap(json, 'alphabet');
    final rawRanges = _requireList(alphabet, 'ranges');
    final ranges = <_IrAlphabetRange>[];
    for (final item in rawRanges) {
      if (item is! Map<String, Object?>) {
        throw const FormatException('alphabet.ranges entry must be an object');
      }
      ranges.add(
        _IrAlphabetRange(
          start: _requireInt(item, 'start'),
          end: _requireInt(item, 'end'),
          classId: _requireInt(item, 'classId'),
        ),
      );
    }

    final registerCount = _requireInt(json, 'registerCount');
    if (registerCount < 0) {
      throw FormatException('registerCount must be >= 0, got $registerCount');
    }

    final rawRules = _requireList(json, 'rules');
    final rules = <_IrRule>[];
    var hasAnyMatchEndReg = false;
    for (var i = 0; i < rawRules.length; i++) {
      final item = rawRules[i];
      if (item is! Map<String, Object?>) {
        throw const FormatException('rules entry must be an object');
      }
      final id = _requireInt(item, 'id');
      if (id != i) {
        throw FormatException('Expected rules[$i].id == $i, got $id');
      }
      final name = _requireString(item, 'name');
      final matchEndReg = _optionalInt(item, 'matchEndReg');
      if (matchEndReg != null) {
        hasAnyMatchEndReg = true;
      }
      final rawCaptures = _requireList(item, 'captures');
      final captures = <_IrCapture>[];
      var maxGroup = 0;
      for (final capObj in rawCaptures) {
        if (capObj is! Map<String, Object?>) {
          throw const FormatException('capture entry must be an object');
        }
        final group = _requireInt(capObj, 'group');
        if (group < 1 || group > 0x7FFF) {
          throw FormatException(
            'capture group must be in 1..32767, got $group',
          );
        }
        if (group > maxGroup) maxGroup = group;
        captures.add(
          _IrCapture(
            group: group,
            name: _optionalString(capObj, 'name'),
            startReg: _requireInt(capObj, 'startReg'),
            endReg: _requireInt(capObj, 'endReg'),
          ),
        );
      }
      rules.add(
        _IrRule(
          id: id,
          name: name,
          matchEndReg: matchEndReg,
          captures: captures,
          maxGroup: maxGroup,
        ),
      );
    }

    final startMap = _requireMap(json, 'startStates');
    final startStates = _IrStartStates(
      startOfInput: _requireInt(startMap, 'startOfInput'),
      afterLineTerminator: _requireInt(startMap, 'afterLineTerminator'),
      afterWord: _requireInt(startMap, 'afterWord'),
      afterLeadSurrogate: _requireInt(startMap, 'afterLeadSurrogate'),
      afterNonWord: _requireInt(startMap, 'afterNonWord'),
    );

    final rawTagCmds = _requireList(json, 'tagCommands');
    final tagCommands = <List<_IrTagOp>>[];
    for (final cmdObj in rawTagCmds) {
      if (cmdObj is! List<Object?>) {
        throw const FormatException('tagCommands entry must be a list');
      }
      final ops = <_IrTagOp>[];
      for (final opObj in cmdObj) {
        if (opObj is! Map<String, Object?>) {
          throw const FormatException('tag op entry must be an object');
        }
        final opName = _requireString(opObj, 'op');
        final dst = _requireInt(opObj, 'dst');
        switch (opName) {
          case 'setPos':
            ops.add(_IrTagOp(kind: _TagOpKind.setPos, dst: dst));
          case 'setNeg':
            ops.add(_IrTagOp(kind: _TagOpKind.setNeg, dst: dst));
          case 'copy':
            final src = _requireInt(opObj, 'src');
            ops.add(_IrTagOp(kind: _TagOpKind.copy, dst: dst, src: src));
          default:
            throw FormatException('Unknown tag command op: $opName');
        }
      }
      tagCommands.add(ops);
    }

    final rawStates = _requireList(json, 'states');
    if (rawStates.isEmpty) {
      throw const FormatException('states must be non-empty');
    }
    final states = <_IrState>[];
    for (var i = 0; i < rawStates.length; i++) {
      final stateObj = rawStates[i];
      if (stateObj is! Map<String, Object?>) {
        throw const FormatException('states entry must be an object');
      }
      final id = _requireInt(stateObj, 'id');
      if (id != i) {
        throw FormatException('Expected states[$i].id == $i, got $id');
      }
      final rawTransitions = _requireList(stateObj, 'transitions');
      final transitions = <int, _IrTransition>{};
      for (final trObj in rawTransitions) {
        if (trObj is! Map<String, Object?>) {
          throw const FormatException('transition entry must be an object');
        }
        final classId = _requireInt(trObj, 'classId');
        transitions[classId] = _IrTransition(
          classId: classId,
          to: _optionalInt(trObj, 'to'),
          tagCmd: _requireInt(trObj, 'tagCmd'),
          lookaheadAcceptRule: _optionalInt(trObj, 'lookaheadAcceptRule'),
          lookaheadTagCmd: _requireInt(trObj, 'lookaheadTagCmd'),
        );
      }
      states.add(
        _IrState(
          id: id,
          acceptRule: _optionalInt(stateObj, 'acceptRule'),
          finalTagCmd: _requireInt(stateObj, 'finalTagCmd'),
          eofAcceptRule: _optionalInt(stateObj, 'eofAcceptRule'),
          eofTagCmd: _requireInt(stateObj, 'eofTagCmd'),
          saveMarker: _requireBool(stateObj, 'saveMarker'),
          transitions: transitions,
        ),
      );
    }

    return _ParsedIr(
      unicode: unicode,
      unicodeIgnoreCaseWordBoundary: iuWordBoundary,
      matchPolicy: matchPolicy,
      ranges: ranges,
      registerCount: registerCount,
      rules: rules,
      hasAnyMatchEndReg: hasAnyMatchEndReg,
      startStates: startStates,
      tagCommands: tagCommands,
      states: states,
    );
  }

  final bool unicode;
  final bool unicodeIgnoreCaseWordBoundary;
  final String matchPolicy;
  final List<_IrAlphabetRange> ranges;
  final int registerCount;
  final List<_IrRule> rules;
  final bool hasAnyMatchEndReg;
  final _IrStartStates startStates;
  final List<List<_IrTagOp>> tagCommands;
  final List<_IrState> states;

  int classifyCodeUnit(int codeUnit) {
    var lo = 0;
    var hi = ranges.length - 1;
    while (lo <= hi) {
      final mid = (lo + hi) >>> 1;
      final range = ranges[mid];
      if (codeUnit < range.start) {
        hi = mid - 1;
      } else if (codeUnit >= range.end) {
        lo = mid + 1;
      } else {
        return range.classId;
      }
    }
    throw StateError(
      'Code unit 0x${codeUnit.toRadixString(16)} is not covered by alphabet',
    );
  }

  static bool _requireBool(Map<String, Object?> map, String key) {
    final value = map[key];
    if (value is! bool) {
      throw FormatException(
        'Expected bool for "$key", got ${value.runtimeType}',
      );
    }
    return value;
  }

  static bool _optionalBool(
    Map<String, Object?> map,
    String key, {
    required bool defaultValue,
  }) {
    if (!map.containsKey(key) || map[key] == null) return defaultValue;
    final value = map[key];
    if (value is! bool) {
      throw FormatException(
        'Expected bool for "$key", got ${value.runtimeType}',
      );
    }
    return value;
  }

  static int _requireInt(Map<String, Object?> map, String key) {
    final value = map[key];
    if (value is! int) {
      throw FormatException(
        'Expected int for "$key", got ${value.runtimeType}',
      );
    }
    return value;
  }

  static int? _optionalInt(Map<String, Object?> map, String key) {
    final value = map[key];
    if (value == null) return null;
    if (value is! int) {
      throw FormatException(
        'Expected int or null for "$key", got ${value.runtimeType}',
      );
    }
    return value;
  }

  static String _requireString(Map<String, Object?> map, String key) {
    final value = map[key];
    if (value is! String) {
      throw FormatException(
        'Expected String for "$key", got ${value.runtimeType}',
      );
    }
    return value;
  }

  static String? _optionalString(Map<String, Object?> map, String key) {
    final value = map[key];
    if (value == null) return null;
    if (value is! String) {
      throw FormatException(
        'Expected String or null for "$key", got ${value.runtimeType}',
      );
    }
    return value;
  }

  static Map<String, Object?> _requireMap(
    Map<String, Object?> map,
    String key,
  ) {
    final value = map[key];
    if (value is! Map<String, Object?>) {
      throw FormatException(
        'Expected JSON object for "$key", got ${value.runtimeType}',
      );
    }
    return value;
  }

  static List<Object?> _requireList(Map<String, Object?> map, String key) {
    final value = map[key];
    if (value is! List<Object?>) {
      throw FormatException(
        'Expected JSON array for "$key", got ${value.runtimeType}',
      );
    }
    return value;
  }
}

/// Independent opaque-box reference interpreter executing a decoded
/// `re2dart-ir` v1 JSON object against [input] starting at UTF-16 offset
/// [start].
///
/// Implements sticky mid-surrogate step-back when `unicode: true` and
/// [stickySurrogateStepBack] is `true`, 5-context lookbehind `startStates`,
/// start-state `saveMarker`, pre-step `lookaheadAcceptRule` before consuming
/// `tagCmd`, non-`saveMarker` dead-exit and EOF acceptance, sequential
/// `tagCommands`, and effective-end `longestMatch` tie-breaking whenever
/// `matchPolicy == 'longestMatch'` and any rule carries `matchEndReg != null`
/// (for both single-rule and multi-rule scanners).
E2eIrMatch? interpretJsonIr(
  Map<String, Object?> irJson,
  String input,
  int start, {
  bool stickySurrogateStepBack = true,
  bool? unicodeIgnoreCaseWordBoundary,
}) {
  RangeError.checkValueInInterval(start, 0, input.length, 'start');

  final ir = _ParsedIr.fromJson(irJson);
  final iuWordBoundary =
      unicodeIgnoreCaseWordBoundary ?? ir.unicodeIgnoreCaseWordBoundary;

  if (ir.unicode &&
      stickySurrogateStepBack &&
      start > 0 &&
      start < input.length &&
      _isLeadSurrogate(input.codeUnitAt(start - 1)) &&
      _isTrailSurrogate(input.codeUnitAt(start))) {
    return _matchAt(ir, input, start - 1, iuWordBoundary) ??
        _matchAt(ir, input, start, iuWordBoundary);
  }

  return _matchAt(ir, input, start, iuWordBoundary);
}

/// Decodes [jsonStr] and executes [interpretJsonIr] at UTF-16 offset [start].
E2eIrMatch? interpretJsonIrString(
  String jsonStr,
  String input,
  int start, {
  bool stickySurrogateStepBack = true,
  bool? unicodeIgnoreCaseWordBoundary,
}) {
  final decoded = jsonDecode(jsonStr);
  if (decoded is! Map<String, Object?>) {
    throw const FormatException(
      'Expected top-level JSON object for ScannerIr.',
    );
  }
  return interpretJsonIr(
    decoded,
    input,
    start,
    stickySurrogateStepBack: stickySurrogateStepBack,
    unicodeIgnoreCaseWordBoundary: unicodeIgnoreCaseWordBoundary,
  );
}

E2eIrMatch? _matchAt(
  _ParsedIr ir,
  String input,
  int start,
  bool iuWordBoundary,
) {
  int state;
  if (start == 0) {
    state = ir.startStates.startOfInput;
  } else {
    final prev = input.codeUnitAt(start - 1);
    if (_isLineTerminator(prev)) {
      state = ir.startStates.afterLineTerminator;
    } else if (_isWordUnit(
      prev,
      unicodeIgnoreCaseWordBoundary: ir.unicode && iuWordBoundary,
    )) {
      state = ir.startStates.afterWord;
    } else if (ir.unicode && _isLeadSurrogate(prev)) {
      state = ir.startStates.afterLeadSurrogate;
    } else {
      state = ir.startStates.afterNonWord;
    }
  }

  final regs = List<int>.filled(ir.registerCount, -1);
  final useEffectiveEnd =
      ir.matchPolicy == 'longestMatch' && ir.hasAnyMatchEndReg;

  var bestRule = -1;
  var bestEnd = -1;
  List<int>? bestRegs;

  void execTagCmd(List<int> targetRegs, int cmdId, int currentPos) {
    if (cmdId == 0) return;
    for (final op in ir.tagCommands[cmdId]) {
      switch (op.kind) {
        case _TagOpKind.setPos:
          targetRegs[op.dst] = currentPos;
        case _TagOpKind.setNeg:
          targetRegs[op.dst] = -1;
        case _TagOpKind.copy:
          targetRegs[op.dst] = targetRegs[op.src];
      }
    }
  }

  void recordCandidate(int candRule, int cmdId, int currentPos) {
    final matchEndReg = ir.rules[candRule].matchEndReg;
    final candRegs = List<int>.of(regs);
    execTagCmd(candRegs, cmdId, currentPos);
    final candEnd = matchEndReg != null ? candRegs[matchEndReg] : currentPos;
    if (matchEndReg != null && candEnd < 0) {
      throw StateError(
        'Rule $candRule accepted at pos $currentPos with unset '
        'matchEndReg $matchEndReg',
      );
    }
    if (!useEffectiveEnd ||
        bestRule == -1 ||
        candEnd > bestEnd ||
        (candEnd == bestEnd && candRule <= bestRule)) {
      bestRule = candRule;
      bestEnd = candEnd;
      bestRegs = candRegs;
    }
  }

  final end = input.length;
  var pos = start;

  // Start-state saveMarker MUST run before the main loop.
  final initState = ir.states[state];
  if (initState.saveMarker) {
    final acceptRule = initState.acceptRule;
    if (acceptRule == null) {
      throw StateError(
        'State ${initState.id} has saveMarker=true but acceptRule=null',
      );
    }
    recordCandidate(acceptRule, initState.finalTagCmd, pos);
  }

  var brokeOnDead = false;
  while (pos < end) {
    final classId = ir.classifyCodeUnit(input.codeUnitAt(pos));
    final s = ir.states[state];
    final t = s.transitions[classId];

    // Step A: Pre-step lookahead acceptance runs BEFORE consuming tagCmd.
    final laRule = t?.lookaheadAcceptRule;
    if (laRule != null) {
      recordCandidate(laRule, t!.lookaheadTagCmd, pos);
    }

    // Step B: Dead transition (missing or to == null).
    final nextState = t?.to;
    if (nextState == null) {
      if (!s.saveMarker && laRule == null && s.acceptRule != null) {
        recordCandidate(s.acceptRule!, s.finalTagCmd, pos);
      }
      brokeOnDead = true;
      break;
    }

    // Step C: Execute consuming tagCmd at pos, advance state and pos.
    execTagCmd(regs, t!.tagCmd, pos);
    state = nextState;
    pos++;

    final entered = ir.states[state];
    if (entered.saveMarker) {
      final acceptRule = entered.acceptRule;
      if (acceptRule == null) {
        throw StateError(
          'State ${entered.id} has saveMarker=true but acceptRule=null',
        );
      }
      recordCandidate(acceptRule, entered.finalTagCmd, pos);
    }
  }

  // Post-loop EOF check: only when loop reached EOF without hitting a dead arc
  // and !finalState.saveMarker. Never fall back to acceptRule if eofAcceptRule
  // is null.
  if (!brokeOnDead) {
    final finalState = ir.states[state];
    if (!finalState.saveMarker && finalState.eofAcceptRule != null) {
      recordCandidate(finalState.eofAcceptRule!, finalState.eofTagCmd, pos);
    }
  }

  if (bestRule < 0) return null;

  final winningRegs = bestRegs!;
  final rule = ir.rules[bestRule];
  final captures = rule.maxGroup == 0
      ? const <(int, int)?>[]
      : List<(int, int)?>.filled(rule.maxGroup, null);
  final namedCaptures = <String, (int, int)?>{};
  for (final cap in rule.captures) {
    final cs = winningRegs[cap.startReg];
    final ce = winningRegs[cap.endReg];
    final span = (cs >= 0 && ce >= 0) ? (cs, ce) : null;
    captures[cap.group - 1] = span;
    if (cap.name != null) {
      namedCaptures[cap.name!] = span;
    }
  }

  return E2eIrMatch(
    ruleId: bestRule,
    start: start,
    end: bestEnd,
    captures: List<(int, int)?>.unmodifiable(captures),
    namedCaptures: Map<String, (int, int)?>.unmodifiable(namedCaptures),
  );
}

// ---------------------------------------------------------------------------
// 3. ScannerIr JSON v1 Schema Validator
// ---------------------------------------------------------------------------

const _requiredTopLevelKeys = <String>{
  'format',
  'version',
  'unicode',
  'matchPolicy',
  'alphabet',
  'registerCount',
  'needsMarker',
  'rules',
  'startStates',
  'tagCommands',
  'states',
};

const _allowedTopLevelKeys = <String>{
  ..._requiredTopLevelKeys,
  'unicodeIgnoreCaseWordBoundary',
};

const _exactStartStateKeys = <String>{
  'startOfInput',
  'afterLineTerminator',
  'afterWord',
  'afterLeadSurrogate',
  'afterNonWord',
};

const _exactAlphabetKeys = <String>{'classCount', 'eofClass', 'ranges'};
const _exactRangeKeys = <String>{'start', 'end', 'classId'};
const _exactRuleKeys = <String>{'id', 'name', 'matchEndReg', 'captures'};
const _requiredCaptureKeys = <String>{'group', 'name', 'startReg', 'endReg'};
const _allowedCaptureKeys = <String>{..._requiredCaptureKeys, 'nullable'};
const _exactStateKeys = <String>{
  'id',
  'acceptRule',
  'finalTagCmd',
  'eofAcceptRule',
  'eofTagCmd',
  'saveMarker',
  'transitions',
};
const _exactTransitionKeys = <String>{
  'classId',
  'to',
  'tagCmd',
  'lookaheadAcceptRule',
  'lookaheadTagCmd',
};

/// Decodes [jsonStr] and asserts every `re2dart-ir` JSON schema v1 invariant.
///
/// Any malformed JSON or schema violation triggers a [TestFailure].
void expectValidScannerIrJson(
  String jsonStr, {
  int? expectedRuleCount,
  bool? expectedUnicode,
  String? expectedMatchPolicy,
}) {
  Object? decoded;
  try {
    decoded = jsonDecode(jsonStr);
  } on FormatException catch (e) {
    fail('ScannerIr JSON is malformed: $e');
  }

  if (decoded is! Map<String, Object?>) {
    fail('Expected top-level JSON object, got ${decoded.runtimeType}');
  }

  // Top-level keys.
  for (final key in _requiredTopLevelKeys) {
    if (!decoded.containsKey(key)) {
      fail('ScannerIr JSON missing required top-level key "$key"');
    }
  }
  for (final key in decoded.keys) {
    if (!_allowedTopLevelKeys.contains(key)) {
      fail('ScannerIr JSON has unrecognized top-level key "$key"');
    }
  }

  final format = decoded['format'];
  if (format is! String || format != 're2dart-ir') {
    fail('Expected format == "re2dart-ir", got $format');
  }

  final version = decoded['version'];
  if (version is! int || version != 1) {
    fail(
      'Expected integer version == 1, got $version (${version.runtimeType})',
    );
  }

  final unicode = decoded['unicode'];
  if (unicode is! bool) {
    fail('Expected bool "unicode", got ${unicode.runtimeType}');
  }
  if (expectedUnicode != null) {
    expect(
      unicode,
      equals(expectedUnicode),
      reason: 'Unexpected IR unicode flag',
    );
  }

  if (decoded.containsKey('unicodeIgnoreCaseWordBoundary') &&
      decoded['unicodeIgnoreCaseWordBoundary'] is! bool) {
    fail(
      'Expected bool "unicodeIgnoreCaseWordBoundary", got '
      '${decoded['unicodeIgnoreCaseWordBoundary'].runtimeType}',
    );
  }

  final matchPolicy = decoded['matchPolicy'];
  if (matchPolicy is! String ||
      (matchPolicy != 'longestMatch' && matchPolicy != 'leftmostFirst')) {
    fail(
      'Expected matchPolicy in {"longestMatch", "leftmostFirst"}, '
      'got $matchPolicy',
    );
  }
  if (expectedMatchPolicy != null) {
    expect(
      matchPolicy,
      equals(expectedMatchPolicy),
      reason: 'Unexpected IR matchPolicy',
    );
  }

  final registerCount = decoded['registerCount'];
  if (registerCount is! int || registerCount < 0) {
    fail('Expected non-negative int "registerCount", got $registerCount');
  }

  final needsMarker = decoded['needsMarker'];
  if (needsMarker is! bool) {
    fail('Expected bool "needsMarker", got ${needsMarker.runtimeType}');
  }

  // Alphabet invariants: eofClass == 0, contiguous gapless `[0, 65536)` over
  // `1..classCount - 1` surjectively.
  final alphabet = decoded['alphabet'];
  if (alphabet is! Map<String, Object?>) {
    fail('Expected object "alphabet", got ${alphabet.runtimeType}');
  }
  _expectExactKeys(alphabet, _exactAlphabetKeys, 'alphabet');

  final eofClass = alphabet['eofClass'];
  if (eofClass is! int || eofClass != 0) {
    fail('Expected alphabet.eofClass == 0, got $eofClass');
  }

  final classCount = alphabet['classCount'];
  if (classCount is! int || classCount < 2 || classCount > 65537) {
    fail('Expected 2 <= alphabet.classCount <= 65537, got $classCount');
  }

  final ranges = alphabet['ranges'];
  if (ranges is! List<Object?> || ranges.isEmpty) {
    fail('Expected non-empty list "alphabet.ranges"');
  }

  final seenClasses = <int>{eofClass};
  var expectedStart = 0;
  for (var i = 0; i < ranges.length; i++) {
    final entry = ranges[i];
    if (entry is! Map<String, Object?>) {
      fail('alphabet.ranges[$i] must be an object');
    }
    _expectExactKeys(entry, _exactRangeKeys, 'alphabet.ranges[$i]');

    final rStart = entry['start'];
    final rEnd = entry['end'];
    final rClassId = entry['classId'];
    if (rStart is! int || rEnd is! int || rClassId is! int) {
      fail('alphabet.ranges[$i] start/end/classId must be ints');
    }
    if (rStart < 0 || rEnd > 65536 || rStart >= rEnd) {
      fail(
        'alphabet.ranges[$i] invalid half-open range [$rStart, $rEnd) '
        '(must satisfy 0 <= start < end <= 65536)',
      );
    }
    if (rStart != expectedStart) {
      fail(
        'alphabet.ranges[$i] breaks contiguity: expected start $expectedStart, '
        'got $rStart',
      );
    }
    if (rClassId < 1 || rClassId >= classCount) {
      fail(
        'alphabet.ranges[$i].classId $rClassId out of range '
        '1..${classCount - 1}',
      );
    }
    seenClasses.add(rClassId);
    expectedStart = rEnd;
  }
  if (expectedStart != 65536) {
    fail('alphabet.ranges must end at 65536, ended at $expectedStart');
  }
  if (seenClasses.length != classCount) {
    fail(
      'alphabet.ranges must cover all classes 1..${classCount - 1} '
      'surjectively; saw ${seenClasses.length} of $classCount classes',
    );
  }

  // Rules & captures.
  final rules = decoded['rules'];
  if (rules is! List<Object?>) {
    fail('Expected list "rules", got ${rules.runtimeType}');
  }
  if (expectedRuleCount != null) {
    expect(
      rules.length,
      equals(expectedRuleCount),
      reason: 'Unexpected IR rule count',
    );
  }

  final ruleHasMatchEndReg = List<bool>.filled(rules.length, false);
  for (var i = 0; i < rules.length; i++) {
    final rule = rules[i];
    if (rule is! Map<String, Object?>) {
      fail('rules[$i] must be an object');
    }
    _expectExactKeys(rule, _exactRuleKeys, 'rules[$i]');

    final id = rule['id'];
    if (id is! int || id != i) {
      fail('rules[$i].id must equal $i, got $id');
    }
    if (rule['name'] is! String) {
      fail('rules[$i].name must be a String');
    }

    final matchEndReg = rule['matchEndReg'];
    if (matchEndReg != null &&
        (matchEndReg is! int ||
            matchEndReg < 0 ||
            matchEndReg >= registerCount)) {
      fail(
        'rules[$i].matchEndReg $matchEndReg out of range '
        '0..${registerCount - 1}',
      );
    }
    ruleHasMatchEndReg[i] = matchEndReg != null;

    final captures = rule['captures'];
    if (captures is! List<Object?>) {
      fail('rules[$i].captures must be a list');
    }
    final seenGroups = <int>{};
    final seenNames = <String>{};
    for (var j = 0; j < captures.length; j++) {
      final cap = captures[j];
      if (cap is! Map<String, Object?>) {
        fail('rules[$i].captures[$j] must be an object');
      }
      for (final key in _requiredCaptureKeys) {
        if (!cap.containsKey(key)) {
          fail('rules[$i].captures[$j] missing required key "$key"');
        }
      }
      for (final key in cap.keys) {
        if (!_allowedCaptureKeys.contains(key)) {
          fail('rules[$i].captures[$j] has unrecognized key "$key"');
        }
      }
      if (cap.containsKey('nullable') && cap['nullable'] is! bool) {
        fail('rules[$i].captures[$j].nullable must be a bool');
      }

      final group = cap['group'];
      if (group is! int || group < 1 || group > 0x7FFF) {
        fail(
          'rules[$i].captures[$j].group must be int in 1..32767, got $group',
        );
      }
      if (!seenGroups.add(group)) {
        fail('rules[$i] contains duplicate capture group $group');
      }

      final capName = cap['name'];
      if (capName != null) {
        if (capName is! String || capName.isEmpty) {
          fail('rules[$i].captures[$j].name must be null or non-empty String');
        }
        if (!seenNames.add(capName)) {
          fail('rules[$i] contains duplicate capture name "$capName"');
        }
      }

      final startReg = cap['startReg'];
      final endReg = cap['endReg'];
      if (startReg is! int || startReg < 0 || startReg >= registerCount) {
        fail(
          'rules[$i].captures[$j].startReg $startReg out of range '
          '0..${registerCount - 1}',
        );
      }
      if (endReg is! int || endReg < 0 || endReg >= registerCount) {
        fail(
          'rules[$i].captures[$j].endReg $endReg out of range '
          '0..${registerCount - 1}',
        );
      }
    }
  }

  // Tag commands.
  final tagCommands = decoded['tagCommands'];
  if (tagCommands is! List<Object?> || tagCommands.isEmpty) {
    fail('Expected non-empty list "tagCommands"');
  }
  final firstCmd = tagCommands[0];
  if (firstCmd is! List<Object?> || firstCmd.isNotEmpty) {
    fail('Expected tagCommands[0] to be an empty list []');
  }

  for (var cmdIdx = 0; cmdIdx < tagCommands.length; cmdIdx++) {
    final cmd = tagCommands[cmdIdx];
    if (cmd is! List<Object?>) {
      fail('tagCommands[$cmdIdx] must be a list');
    }
    for (var opIdx = 0; opIdx < cmd.length; opIdx++) {
      final opObj = cmd[opIdx];
      if (opObj is! Map<String, Object?>) {
        fail('tagCommands[$cmdIdx][$opIdx] must be an object');
      }
      final op = opObj['op'];
      if (op is! String) {
        fail('tagCommands[$cmdIdx][$opIdx].op must be a String');
      }
      final dst = opObj['dst'];
      if (dst is! int || dst < 0 || dst >= registerCount) {
        fail(
          'tagCommands[$cmdIdx][$opIdx].dst $dst out of range '
          '0..${registerCount - 1}',
        );
      }
      switch (op) {
        case 'setPos':
        case 'setNeg':
          for (final key in opObj.keys) {
            if (key != 'op' && key != 'dst' && key != 'src') {
              fail(
                'tagCommands[$cmdIdx][$opIdx] has unrecognized key "$key"',
              );
            }
          }
          if (opObj['src'] != null) {
            fail('tagCommands[$cmdIdx][$opIdx] ($op) must not specify "src"');
          }
        case 'copy':
          for (final key in opObj.keys) {
            if (key != 'op' && key != 'dst' && key != 'src') {
              fail(
                'tagCommands[$cmdIdx][$opIdx] has unrecognized key "$key"',
              );
            }
          }
          final src = opObj['src'];
          if (src is! int || src < 0 || src >= registerCount) {
            fail(
              'tagCommands[$cmdIdx][$opIdx] (copy) src $src out of range '
              '0..${registerCount - 1}',
            );
          }
        default:
          fail(
            'tagCommands[$cmdIdx][$opIdx].op "$op" is not in '
            '{"setPos", "setNeg", "copy"}',
          );
      }
    }
  }

  // States & transitions.
  final states = decoded['states'];
  if (states is! List<Object?> || states.isEmpty) {
    fail('Expected non-empty list "states"');
  }

  final stateCount = states.length;
  final stateAcceptRules = List<int?>.filled(stateCount, null);
  final stateEofAcceptRules = List<int?>.filled(stateCount, null);
  final stateSaveMarkers = List<bool>.filled(stateCount, false);
  final stateTransitions =
      List<List<({int classId, int? to, int? laRule})>>.generate(
        stateCount,
        (_) => <({int classId, int? to, int? laRule})>[],
        growable: false,
      );

  var anySaveMarker = false;
  for (var i = 0; i < stateCount; i++) {
    final st = states[i];
    if (st is! Map<String, Object?>) {
      fail('states[$i] must be an object');
    }
    _expectExactKeys(st, _exactStateKeys, 'states[$i]');

    final id = st['id'];
    if (id is! int || id != i) {
      fail('states[$i].id must equal $i, got $id');
    }

    final acceptRule = st['acceptRule'];
    if (acceptRule is! int? ||
        (acceptRule != null &&
            (acceptRule < 0 || acceptRule >= rules.length))) {
      fail('states[$i].acceptRule $acceptRule out of range');
    }
    stateAcceptRules[i] = acceptRule;

    final finalTagCmd = st['finalTagCmd'];
    if (finalTagCmd is! int ||
        finalTagCmd < 0 ||
        finalTagCmd >= tagCommands.length) {
      fail('states[$i].finalTagCmd $finalTagCmd out of range');
    }

    final eofAcceptRule = st['eofAcceptRule'];
    if (eofAcceptRule is! int? ||
        (eofAcceptRule != null &&
            (eofAcceptRule < 0 || eofAcceptRule >= rules.length))) {
      fail('states[$i].eofAcceptRule $eofAcceptRule out of range');
    }
    stateEofAcceptRules[i] = eofAcceptRule;

    final eofTagCmd = st['eofTagCmd'];
    if (eofTagCmd is! int || eofTagCmd < 0 || eofTagCmd >= tagCommands.length) {
      fail('states[$i].eofTagCmd $eofTagCmd out of range');
    }

    final saveMarker = st['saveMarker'];
    if (saveMarker is! bool) {
      fail('states[$i].saveMarker must be a bool');
    }
    stateSaveMarkers[i] = saveMarker;
    if (saveMarker) {
      anySaveMarker = true;
      if (acceptRule == null) {
        fail('states[$i] has saveMarker == true but acceptRule == null');
      }
    }

    if (acceptRule == null && finalTagCmd != 0) {
      fail(
        'states[$i] has acceptRule == null so finalTagCmd must be 0, '
        'got $finalTagCmd',
      );
    }
    if (eofAcceptRule == null && eofTagCmd != 0) {
      fail(
        'states[$i] has eofAcceptRule == null so eofTagCmd must be 0, '
        'got $eofTagCmd',
      );
    }
    // Pass 8 DCE-safe: require eofAcceptRule == acceptRule when accepting,
    // without requiring eofTagCmd == finalTagCmd.
    if (acceptRule != null && eofAcceptRule != acceptRule) {
      fail(
        'states[$i] has acceptRule == $acceptRule so eofAcceptRule must '
        'match, got $eofAcceptRule',
      );
    }

    final transitions = st['transitions'];
    if (transitions is! List<Object?>) {
      fail('states[$i].transitions must be a list');
    }
    final seenClassIds = <int>{};
    for (var j = 0; j < transitions.length; j++) {
      final tr = transitions[j];
      if (tr is! Map<String, Object?>) {
        fail('states[$i].transitions[$j] must be an object');
      }
      _expectExactKeys(
        tr,
        _exactTransitionKeys,
        'states[$i].transitions[$j]',
      );

      final classId = tr['classId'];
      if (classId is! int || classId < 1 || classId >= classCount) {
        fail(
          'states[$i].transitions[$j].classId $classId out of range '
          '1..${classCount - 1}',
        );
      }
      if (!seenClassIds.add(classId)) {
        fail('states[$i] has duplicate transition for classId $classId');
      }

      final to = tr['to'];
      if (to is! int? || (to != null && (to < 0 || to >= stateCount))) {
        fail('states[$i].transitions[$j].to $to out of range');
      }

      final tagCmd = tr['tagCmd'];
      if (tagCmd is! int || tagCmd < 0 || tagCmd >= tagCommands.length) {
        fail('states[$i].transitions[$j].tagCmd $tagCmd out of range');
      }

      final laRule = tr['lookaheadAcceptRule'];
      if (laRule is! int? ||
          (laRule != null && (laRule < 0 || laRule >= rules.length))) {
        fail(
          'states[$i].transitions[$j].lookaheadAcceptRule $laRule out of range',
        );
      }

      final laTagCmd = tr['lookaheadTagCmd'];
      if (laTagCmd is! int || laTagCmd < 0 || laTagCmd >= tagCommands.length) {
        fail(
          'states[$i].transitions[$j].lookaheadTagCmd $laTagCmd out of range',
        );
      }

      if (to == null && tagCmd != 0) {
        fail(
          'states[$i].transitions[$j] has to == null so tagCmd must be 0, '
          'got $tagCmd',
        );
      }
      if (laRule == null && laTagCmd != 0) {
        fail(
          'states[$i].transitions[$j] has lookaheadAcceptRule == null so '
          'lookaheadTagCmd must be 0, got $laTagCmd',
        );
      }
      if (acceptRule != null && laRule != null) {
        fail(
          'states[$i] already has acceptRule == $acceptRule so transition '
          'classId=$classId must not carry lookaheadAcceptRule=$laRule',
        );
      }

      stateTransitions[i].add((classId: classId, to: to, laRule: laRule));
    }
  }

  // Pass-6 `fallthru` fixpoint: a rule acceptance is guaranteed to dominate
  // any predecessor accepting state iff `ruleId != null` and it does not use
  // `matchEndReg != null` under `longestMatch` (single-rule or multi-rule,
  // per PROJECT.md § Architectural Decisions #5 in lockstep with M3
  // `fallback.dart`).
  //
  // A state `q` is fallthru iff `!isGuaranteedAccept(stateAcceptRules[q])` and
  // entering `q` can reach EOF without a guaranteed accept (`saveMarker == true`
  // suppresses `eofAcceptRule` at EOF in runtime semantics), hit an implicit or
  // explicit dead arc without a guaranteed lookahead accept, or transition via
  // a non-guaranteed lookahead edge into another fallthru state.
  final enforceMatchEndFallthru = matchPolicy == 'longestMatch';
  bool isGuaranteedAccept(int? ruleId) =>
      ruleId != null &&
      !(enforceMatchEndFallthru && ruleHasMatchEndReg[ruleId]);

  final fallthru = List<bool>.filled(stateCount, false);
  for (var q = 0; q < stateCount; q++) {
    if (isGuaranteedAccept(stateAcceptRules[q])) continue;
    final transList = stateTransitions[q];
    final hasImplicitDead = transList.length < classCount - 1;
    final hasExplicitDead = transList.any(
      (t) => !isGuaranteedAccept(t.laRule) && t.to == null,
    );
    final eofGuaranteed =
        !stateSaveMarkers[q] && isGuaranteedAccept(stateEofAcceptRules[q]);
    if (!eofGuaranteed || hasImplicitDead || hasExplicitDead) {
      fallthru[q] = true;
    }
  }
  var changed = true;
  while (changed) {
    changed = false;
    for (var q = 0; q < stateCount; q++) {
      if (isGuaranteedAccept(stateAcceptRules[q]) || fallthru[q]) continue;
      for (final t in stateTransitions[q]) {
        if (!isGuaranteedAccept(t.laRule) && t.to != null && fallthru[t.to!]) {
          fallthru[q] = true;
          changed = true;
          break;
        }
      }
    }
  }

  var anyLookaheadFallback = false;
  for (var i = 0; i < stateCount; i++) {
    for (final t in stateTransitions[i]) {
      if (stateAcceptRules[i] != null &&
          t.laRule == null &&
          t.to != null &&
          fallthru[t.to!] &&
          !stateSaveMarkers[i]) {
        fail(
          'states[$i] has acceptRule == ${stateAcceptRules[i]} and transitions '
          'on classId=${t.classId} into fallthru state ${t.to}, so saveMarker '
          'must be true',
        );
      }
      if (t.laRule != null && t.to != null && fallthru[t.to!]) {
        anyLookaheadFallback = true;
      }
    }
  }

  if ((anySaveMarker || anyLookaheadFallback) && !needsMarker) {
    fail(
      anySaveMarker
          ? 'IR has state(s) with saveMarker == true, so needsMarker must be '
                'true'
          : 'IR has lookahead fallback transition(s) into fallthru state(s), '
                'so needsMarker must be true',
    );
  }

  // Start states.
  final startStates = decoded['startStates'];
  if (startStates is! Map<String, Object?>) {
    fail('Expected object "startStates", got ${startStates.runtimeType}');
  }
  _expectExactKeys(startStates, _exactStartStateKeys, 'startStates');
  for (final key in _exactStartStateKeys) {
    final stId = startStates[key];
    if (stId is! int || stId < 0 || stId >= states.length) {
      fail('startStates.$key ($stId) out of range 0..${states.length - 1}');
    }
  }
}

void _expectExactKeys(
  Map<String, Object?> map,
  Set<String> expected,
  String context,
) {
  for (final key in expected) {
    if (!map.containsKey(key)) {
      fail('$context missing required key "$key"');
    }
  }
  for (final key in map.keys) {
    if (!expected.contains(key)) {
      fail('$context has unrecognized key "$key"');
    }
  }
}

// ---------------------------------------------------------------------------
// 4. Graphviz DOT Validator (Character-Level Lexer + Recursive-Descent Parser)
// ---------------------------------------------------------------------------

enum _DotTokenKind {
  ident,
  number,
  quotedString,
  htmlString,
  lBrace,
  rBrace,
  lBracket,
  rBracket,
  equals,
  semicolon,
  comma,
  colon,
  plus,
  arrow,
  eof,
}

const _dotReservedKeywords = <String>{
  'node',
  'edge',
  'graph',
  'digraph',
  'strict',
  'subgraph',
};

final class _DotToken {
  const _DotToken(this.kind, this.lexeme, this.offset, {this.unquoted});

  final _DotTokenKind kind;
  final String lexeme;
  final int offset;
  final String? unquoted;

  bool get isId =>
      (kind == _DotTokenKind.ident &&
          !_dotReservedKeywords.contains(lexeme.toLowerCase())) ||
      kind == _DotTokenKind.number ||
      kind == _DotTokenKind.quotedString ||
      kind == _DotTokenKind.htmlString;

  String get idValue => unquoted ?? lexeme;
}

List<_DotToken> _lexDot(String dot) {
  final tokens = <_DotToken>[];
  final len = dot.length;
  var i = 0;
  var atLineStart = true;

  bool isIdentStart(int cu) =>
      (cu >= 0x41 && cu <= 0x5A) ||
      (cu >= 0x61 && cu <= 0x7A) ||
      cu == 0x5F ||
      cu >= 0x80;

  bool isIdentPart(int cu) => isIdentStart(cu) || (cu >= 0x30 && cu <= 0x39);

  bool isDigit(int cu) => cu >= 0x30 && cu <= 0x39;

  while (i < len) {
    final cu = dot.codeUnitAt(i);

    // Whitespace.
    if (cu == 0x20 || cu == 0x09 || cu == 0x0C) {
      i++;
      continue;
    }
    if (cu == 0x0A || cu == 0x0D) {
      i++;
      atLineStart = true;
      continue;
    }

    // `#` preprocessor comment at start of line.
    if (cu == 0x23 && atLineStart) {
      while (i < len && dot.codeUnitAt(i) != 0x0A) {
        if (dot.codeUnitAt(i) == 0x00) {
          fail('Raw NUL character in DOT comment at offset $i');
        }
        i++;
      }
      continue;
    }

    // `//` line comment and `/* ... */` block comment.
    if (cu == 0x2F && i + 1 < len) {
      final next = dot.codeUnitAt(i + 1);
      if (next == 0x2F) {
        i += 2;
        while (i < len && dot.codeUnitAt(i) != 0x0A) {
          if (dot.codeUnitAt(i) == 0x00) {
            fail('Raw NUL character in DOT comment at offset $i');
          }
          i++;
        }
        continue;
      }
      if (next == 0x2A) {
        final start = i;
        i += 2;
        var closed = false;
        while (i + 1 < len) {
          final c = dot.codeUnitAt(i);
          if (c == 0x00) {
            fail('Raw NUL character in DOT block comment at offset $i');
          }
          if (c == 0x2A && dot.codeUnitAt(i + 1) == 0x2F) {
            i += 2;
            closed = true;
            break;
          }
          i++;
        }
        if (!closed) {
          fail('Unterminated block comment in DOT graph at offset $start');
        }
        atLineStart = false;
        continue;
      }
    }

    atLineStart = false;

    // Double-quoted string with exact backslash-parity handling.
    if (cu == 0x22) {
      final start = i;
      i++;
      final buf = StringBuffer();
      var closed = false;
      while (i < len) {
        final c = dot.codeUnitAt(i);
        if (c == 0x5C) {
          // Backslash escape pair or `\` + newline line continuation.
          if (i + 1 >= len) {
            fail('Unterminated escape in DOT string at offset $start');
          }
          final escaped = dot.codeUnitAt(i + 1);
          if (escaped == 0x00) {
            fail('Invalid NUL escape in DOT quoted string at offset ${i + 1}');
          }
          if (escaped == 0x0D && i + 2 < len && dot.codeUnitAt(i + 2) == 0x0A) {
            i += 3;
            continue;
          }
          if (escaped == 0x0A) {
            i += 2;
            continue;
          }
          if (escaped == 0x0D) {
            fail(
              'Unescaped carriage return in DOT quoted string at offset '
              '${i + 1}',
            );
          }
          if (escaped == 0x22 || escaped == 0x5C) {
            buf.writeCharCode(escaped);
          } else {
            buf.writeCharCode(0x5C);
            buf.writeCharCode(escaped);
          }
          i += 2;
        } else if (c == 0x22) {
          i++;
          closed = true;
          break;
        } else if (c == 0x0A || c == 0x0D || c == 0x00) {
          fail(
            'Unescaped control/newline character in DOT quoted string at '
            'offset $i',
          );
        } else {
          buf.writeCharCode(c);
          i++;
        }
      }
      if (!closed) {
        fail('Unterminated quoted string in DOT graph at offset $start');
      }
      tokens.add(
        _DotToken(
          _DotTokenKind.quotedString,
          dot.substring(start, i),
          start,
          unquoted: buf.toString(),
        ),
      );
      continue;
    }

    // HTML-like string `<...>`.
    if (cu == 0x3C) {
      final start = i;
      var depth = 1;
      i++;
      while (i < len && depth > 0) {
        final c = dot.codeUnitAt(i);
        if (c == 0x00) {
          fail(
            'Raw NUL character in HTML-like string in DOT graph at offset $i',
          );
        }
        if (c == 0x3C) {
          depth++;
        } else if (c == 0x3E) {
          depth--;
        }
        i++;
      }
      if (depth != 0) {
        fail('Unterminated HTML-like string in DOT graph at offset $start');
      }
      tokens.add(
        _DotToken(
          _DotTokenKind.htmlString,
          dot.substring(start, i),
          start,
          unquoted: dot.substring(start + 1, i - 1),
        ),
      );
      continue;
    }

    // Edge operators `->` and disallowed `--`.
    if (cu == 0x2D && i + 1 < len) {
      final next = dot.codeUnitAt(i + 1);
      if (next == 0x3E) {
        tokens.add(_DotToken(_DotTokenKind.arrow, '->', i));
        i += 2;
        continue;
      }
      if (next == 0x2D) {
        fail(
          'Undirected edge operator "--" at offset $i is invalid in a '
          'Graphviz digraph',
        );
      }
    }

    // Single-character punctuation.
    switch (cu) {
      case 0x7B: // {
        tokens.add(_DotToken(_DotTokenKind.lBrace, '{', i));
        i++;
        continue;
      case 0x7D: // }
        tokens.add(_DotToken(_DotTokenKind.rBrace, '}', i));
        i++;
        continue;
      case 0x5B: // [
        tokens.add(_DotToken(_DotTokenKind.lBracket, '[', i));
        i++;
        continue;
      case 0x5D: // ]
        tokens.add(_DotToken(_DotTokenKind.rBracket, ']', i));
        i++;
        continue;
      case 0x3D: // =
        tokens.add(_DotToken(_DotTokenKind.equals, '=', i));
        i++;
        continue;
      case 0x3B: // ;
        tokens.add(_DotToken(_DotTokenKind.semicolon, ';', i));
        i++;
        continue;
      case 0x2C: // ,
        tokens.add(_DotToken(_DotTokenKind.comma, ',', i));
        i++;
        continue;
      case 0x3A: // :
        tokens.add(_DotToken(_DotTokenKind.colon, ':', i));
        i++;
        continue;
      case 0x2B: // +
        tokens.add(_DotToken(_DotTokenKind.plus, '+', i));
        i++;
        continue;
    }

    // Numerals: `-?(?:\.[0-9]+|[0-9]+(?:\.[0-9]*)?)`.
    if (isDigit(cu) ||
        (cu == 0x2E && i + 1 < len && isDigit(dot.codeUnitAt(i + 1))) ||
        (cu == 0x2D &&
            i + 1 < len &&
            (isDigit(dot.codeUnitAt(i + 1)) ||
                (dot.codeUnitAt(i + 1) == 0x2E &&
                    i + 2 < len &&
                    isDigit(dot.codeUnitAt(i + 2)))))) {
      final start = i;
      if (dot.codeUnitAt(i) == 0x2D) i++;
      if (i < len && dot.codeUnitAt(i) == 0x2E) {
        i++;
        while (i < len && isDigit(dot.codeUnitAt(i))) {
          i++;
        }
      } else {
        while (i < len && isDigit(dot.codeUnitAt(i))) {
          i++;
        }
        if (i < len && dot.codeUnitAt(i) == 0x2E) {
          i++;
          while (i < len && isDigit(dot.codeUnitAt(i))) {
            i++;
          }
        }
      }
      tokens.add(
        _DotToken(_DotTokenKind.number, dot.substring(start, i), start),
      );
      continue;
    }

    // Identifiers.
    if (isIdentStart(cu)) {
      final start = i;
      i++;
      while (i < len && isIdentPart(dot.codeUnitAt(i))) {
        i++;
      }
      tokens.add(
        _DotToken(_DotTokenKind.ident, dot.substring(start, i), start),
      );
      continue;
    }

    fail(
      'Unexpected character "${String.fromCharCode(cu)}" '
      '(0x${cu.toRadixString(16)}) in DOT graph at offset $i',
    );
  }

  tokens.add(_DotToken(_DotTokenKind.eof, '', len));
  return tokens;
}

final class _DotParser {
  _DotParser(this.tokens);

  final List<_DotToken> tokens;
  int pos = 0;
  int nodeCount = 0;
  int edgeCount = 0;

  _DotToken get current => tokens[pos];

  _DotToken peek(int offset) {
    final idx = pos + offset;
    return idx < tokens.length ? tokens[idx] : tokens.last;
  }

  _DotToken advance() => tokens[pos++];

  bool matchKeyword(String keyword) {
    if (current.kind == _DotTokenKind.ident &&
        current.lexeme.toLowerCase() == keyword) {
      advance();
      return true;
    }
    return false;
  }

  void expectKind(_DotTokenKind kind, String description) {
    if (current.kind != kind) {
      fail(
        'Expected $description in DOT graph at offset ${current.offset}, '
        'found "${current.lexeme}" (${current.kind.name})',
      );
    }
    advance();
  }

  String _parseIdWithConcat() {
    if (!current.isId) {
      fail(
        'Expected DOT ID at offset ${current.offset}, '
        'found "${current.lexeme}" (${current.kind.name})',
      );
    }
    final first = advance();
    if (first.kind != _DotTokenKind.quotedString ||
        current.kind != _DotTokenKind.plus) {
      return first.idValue;
    }
    final buf = StringBuffer(first.idValue);
    while (current.kind == _DotTokenKind.plus) {
      advance();
      if (current.kind != _DotTokenKind.quotedString) {
        fail(
          'Expected quoted string after "+" in DOT graph at offset '
          '${current.offset}',
        );
      }
      buf.write(advance().idValue);
    }
    return buf.toString();
  }

  void parseGraph({String? expectedGraphName}) {
    matchKeyword('strict');

    if (!matchKeyword('digraph')) {
      fail(
        'Expected Graphviz "digraph" header at offset ${current.offset}, '
        'found "${current.lexeme}"',
      );
    }

    String? graphName;
    if (current.isId) {
      graphName = _parseIdWithConcat();
    }
    if (expectedGraphName != null) {
      expect(
        graphName,
        equals(expectedGraphName),
        reason: 'Unexpected DOT graph name',
      );
    }

    expectKind(_DotTokenKind.lBrace, '"{"');
    _parseStmtList();
    expectKind(_DotTokenKind.rBrace, '"}"');

    if (current.kind != _DotTokenKind.eof) {
      fail(
        'Unexpected trailing token "${current.lexeme}" after closing "}" in '
        'DOT graph at offset ${current.offset}',
      );
    }

    if (nodeCount + edgeCount < 1) {
      fail('DOT graph must be non-empty (contain at least one node or edge)');
    }
  }

  void _parseStmtList() {
    while (current.kind != _DotTokenKind.rBrace &&
        current.kind != _DotTokenKind.eof) {
      if (current.kind == _DotTokenKind.semicolon) {
        advance();
        continue;
      }
      _parseStmt();
      if (current.kind == _DotTokenKind.semicolon) {
        advance();
      }
    }
  }

  void _parseStmt() {
    // Subgraph statement (possibly followed by `->` edge tail).
    if ((current.kind == _DotTokenKind.ident &&
            current.lexeme.toLowerCase() == 'subgraph') ||
        current.kind == _DotTokenKind.lBrace) {
      _parseSubgraph();
      if (current.kind == _DotTokenKind.arrow) {
        _parseEdgeRhs();
        _parseOptionalAttrLists();
      }
      return;
    }

    // Graph / node / edge default attribute statement: `(graph|node|edge) [...]`.
    if (current.kind == _DotTokenKind.ident &&
        const {
          'graph',
          'node',
          'edge',
        }.contains(current.lexeme.toLowerCase()) &&
        peek(1).kind == _DotTokenKind.lBracket) {
      advance();
      _parseAttrList();
      _parseOptionalAttrLists();
      return;
    }

    // Graph-level `ID = ID` attribute assignment (including `+`-concatenated
    // quoted string LHS such as `"rank" + "dir" = "LR"`).
    if (_isGraphAttrAssignment()) {
      _parseIdWithConcat();
      advance(); // '='
      _parseIdWithConcat();
      return;
    }

    // Node or edge statement.
    _parseNodeId();
    if (current.kind == _DotTokenKind.arrow) {
      _parseEdgeRhs();
      _parseOptionalAttrLists();
    } else {
      nodeCount++;
      _parseOptionalAttrLists();
    }
  }

  bool _isGraphAttrAssignment() {
    if (!current.isId) return false;
    var lookahead = 1;
    if (current.kind == _DotTokenKind.quotedString) {
      while (peek(lookahead).kind == _DotTokenKind.plus &&
          peek(lookahead + 1).kind == _DotTokenKind.quotedString) {
        lookahead += 2;
      }
    }
    return peek(lookahead).kind == _DotTokenKind.equals;
  }

  void _parseSubgraph() {
    if (matchKeyword('subgraph')) {
      if (current.isId) {
        _parseIdWithConcat();
      }
    }
    expectKind(_DotTokenKind.lBrace, '"{"');
    _parseStmtList();
    expectKind(_DotTokenKind.rBrace, '"}"');
  }

  void _parseNodeId() {
    _parseIdWithConcat();
    if (current.kind == _DotTokenKind.colon) {
      advance();
      _parseIdWithConcat();
      if (current.kind == _DotTokenKind.colon) {
        advance();
        _parseIdWithConcat();
      }
    }
  }

  void _parseEdgeRhs() {
    while (current.kind == _DotTokenKind.arrow) {
      advance();
      edgeCount++;
      if ((current.kind == _DotTokenKind.ident &&
              current.lexeme.toLowerCase() == 'subgraph') ||
          current.kind == _DotTokenKind.lBrace) {
        _parseSubgraph();
      } else {
        _parseNodeId();
      }
    }
  }

  void _parseOptionalAttrLists() {
    while (current.kind == _DotTokenKind.lBracket) {
      _parseAttrList();
    }
  }

  void _parseAttrList() {
    expectKind(_DotTokenKind.lBracket, '"["');
    while (current.kind != _DotTokenKind.rBracket) {
      if (current.kind == _DotTokenKind.eof) {
        fail('Unterminated attribute list "[" in DOT graph');
      }
      _parseIdWithConcat();
      expectKind(_DotTokenKind.equals, '"=" inside DOT attribute list');
      _parseIdWithConcat();
      if (current.kind == _DotTokenKind.comma ||
          current.kind == _DotTokenKind.semicolon) {
        advance();
      }
    }
    expectKind(_DotTokenKind.rBracket, '"]"');
  }
}

/// Validates that [dot] is syntactically valid Graphviz `digraph` syntax with
/// balanced delimiters, properly escaped attributes, directed edges only, and
/// at least one node or edge statement.
void expectValidDotGraph(String dot, {String? expectedGraphName}) {
  _expectNoLoneSurrogates(dot, 'DOT graph');
  final tokens = _lexDot(dot);
  _DotParser(tokens).parseGraph(expectedGraphName: expectedGraphName);
}

// ---------------------------------------------------------------------------
// 5. Mermaid stateDiagram-v2 Validator
// ---------------------------------------------------------------------------

const _mermaidReservedKeywords = <String>{
  'direction',
  'state',
  'note',
  'end',
  'classDef',
  'class',
  'style',
};

final _mermaidDirectionRe = RegExp(r'^direction\s+(?:TB|BT|LR|RL)\s*;?$');
final _mermaidClassDefRe = RegExp(r'^classDef\s+[A-Za-z_][A-Za-z0-9_-]*\s+\S');
final _mermaidClassAssignRe = RegExp(
  r'^class\s+([A-Za-z0-9_]+(?:-[A-Za-z0-9_]+)*(?:\s*,\s*[A-Za-z0-9_]+(?:-[A-Za-z0-9_]+)*)*)\s+[A-Za-z_][A-Za-z0-9_-]*\s*;?$',
);
final _mermaidStyleRe = RegExp(
  r'^style\s+([A-Za-z0-9_]+(?:-[A-Za-z0-9_]+)*)\s+\S',
);
final _mermaidNoteSingleRe = RegExp(
  r'^note\s+(?:left|right)\s+of\s+([A-Za-z0-9_]+(?:-[A-Za-z0-9_]+)*)\s*:\s*(.*)$',
);
final _mermaidNoteMultiStartRe = RegExp(
  r'^note\s+(?:left|right)\s+of\s+([A-Za-z0-9_]+(?:-[A-Za-z0-9_]+)*)$',
);
final _mermaidStateAliasRe = RegExp(
  r'^state\s+(".*")\s+as\s+([A-Za-z0-9_]+(?:-[A-Za-z0-9_]+)*)(\s*\{)?$',
);
final _mermaidStateStereoRe = RegExp(
  r'^state\s+([A-Za-z0-9_]+(?:-[A-Za-z0-9_]+)*)\s+<<(?:choice|fork|join)>>$',
);
final _mermaidStateBlockRe = RegExp(
  r'^state\s+([A-Za-z0-9_]+(?:-[A-Za-z0-9_]+)*)(?:\s*(\{))?$',
);
final _mermaidTransitionRe = RegExp(
  r'^(\[\*\]|([A-Za-z0-9_]+(?:-[A-Za-z0-9_]+)*)(?::::[A-Za-z_][A-Za-z0-9_-]*)?)\s*-->\s*(\[\*\]|([A-Za-z0-9_]+(?:-[A-Za-z0-9_]+)*)(?::::[A-Za-z_][A-Za-z0-9_-]*)?)(?:\s*:(?!:)\s*(.*))?$',
);
final _mermaidStateDescRe = RegExp(
  r'^([A-Za-z0-9_]+(?:-[A-Za-z0-9_]+)*)(?::::[A-Za-z_][A-Za-z0-9_-]*)?\s*:(?!:)\s*(.+)$',
);
final _mermaidStateClassRe = RegExp(
  r'^([A-Za-z0-9_]+(?:-[A-Za-z0-9_]+)*):::[A-Za-z_][A-Za-z0-9_-]*$',
);
final _mermaidEntityRe = RegExp(r'#(?:(\d+)|[A-Za-z][A-Za-z0-9]*);');

/// Validates that [mermaid] is a valid Mermaid `stateDiagram-v2` diagram with
/// a top-level entry arrow `[*] --> <state>`, balanced blocks/notes/quotes,
/// and proper escaping (no lone UTF-16 surrogates or raw ASCII control
/// characters).
void expectValidMermaidDiagram(String mermaid) {
  _expectNoLoneSurrogates(mermaid, 'Mermaid diagram');

  final normalized = mermaid.replaceAll('\r\n', '\n');
  for (var i = 0; i < normalized.length; i++) {
    final cu = normalized.codeUnitAt(i);
    if ((cu < 0x20 && cu != 0x0A && cu != 0x09) || cu == 0x7F) {
      fail(
        'Mermaid diagram contains raw ASCII control character '
        '0x${cu.toRadixString(16).padLeft(2, '0')} at offset $i',
      );
    }
  }

  final lines = normalized.split('\n');
  var idx = 0;
  while (idx < lines.length) {
    final trimmed = lines[idx].trim();
    if (trimmed.isEmpty || trimmed.startsWith('%%')) {
      idx++;
      continue;
    }
    break;
  }

  if (idx >= lines.length) {
    fail('Mermaid diagram is empty');
  }

  final header = lines[idx].trim();
  if (header != 'stateDiagram-v2') {
    fail(
      'Expected Mermaid diagram to start with "stateDiagram-v2", '
      'found "$header" on line ${idx + 1}',
    );
  }
  idx++;

  var braceDepth = 0;
  var inMultilineNote = false;
  var hasEntryArrow = false;

  for (; idx < lines.length; idx++) {
    final lineNumber = idx + 1;
    final trimmed = lines[idx].trim();

    if (inMultilineNote) {
      if (trimmed == 'end note') {
        inMultilineNote = false;
      } else {
        _expectNoRawTabOrControl(trimmed, lineNumber, 'multi-line note');
      }
      continue;
    }

    if (trimmed.isEmpty || trimmed.startsWith('%%')) {
      continue;
    }

    if (trimmed == '}') {
      braceDepth--;
      if (braceDepth < 0) {
        fail('Unmatched closing "}" in Mermaid diagram at line $lineNumber');
      }
      continue;
    }

    if (_mermaidDirectionRe.hasMatch(trimmed)) {
      _expectNoRawTabOrControl(trimmed, lineNumber, 'direction');
      continue;
    }

    if (_mermaidClassDefRe.hasMatch(trimmed)) {
      _expectNoRawTabOrControl(trimmed, lineNumber, 'classDef');
      continue;
    }

    final classAssign = _mermaidClassAssignRe.firstMatch(trimmed);
    if (classAssign != null) {
      _expectNoRawTabOrControl(trimmed, lineNumber, 'class');
      for (final rawId in classAssign.group(1)!.split(',')) {
        _expectValidMermaidStateId(rawId.trim(), lineNumber);
      }
      continue;
    }

    final styleMatch = _mermaidStyleRe.firstMatch(trimmed);
    if (styleMatch != null) {
      _expectNoRawTabOrControl(trimmed, lineNumber, 'style');
      _expectValidMermaidStateId(styleMatch.group(1)!, lineNumber);
      continue;
    }

    final noteSingle = _mermaidNoteSingleRe.firstMatch(trimmed);
    if (noteSingle != null) {
      _expectValidMermaidStateId(noteSingle.group(1)!, lineNumber);
      _expectNoRawTabOrControl(trimmed, lineNumber, 'note');
      continue;
    }

    final noteMulti = _mermaidNoteMultiStartRe.firstMatch(trimmed);
    if (noteMulti != null) {
      _expectValidMermaidStateId(noteMulti.group(1)!, lineNumber);
      inMultilineNote = true;
      continue;
    }

    final stateAlias = _mermaidStateAliasRe.firstMatch(trimmed);
    if (stateAlias != null) {
      _validateMermaidQuotedText(stateAlias.group(1)!, lineNumber);
      _expectValidMermaidStateId(stateAlias.group(2)!, lineNumber);
      if (stateAlias.group(3) != null) {
        braceDepth++;
      }
      continue;
    }

    final stateStereo = _mermaidStateStereoRe.firstMatch(trimmed);
    if (stateStereo != null) {
      _expectValidMermaidStateId(stateStereo.group(1)!, lineNumber);
      continue;
    }

    final stateBlock = _mermaidStateBlockRe.firstMatch(trimmed);
    if (stateBlock != null) {
      _expectValidMermaidStateId(stateBlock.group(1)!, lineNumber);
      if (stateBlock.group(2) != null) {
        braceDepth++;
      }
      continue;
    }

    final transition = _mermaidTransitionRe.firstMatch(trimmed);
    if (transition != null) {
      final from = transition.group(1)!;
      final fromId = transition.group(2);
      final to = transition.group(3)!;
      final toId = transition.group(4);
      if (fromId != null) {
        _expectValidMermaidStateId(fromId, lineNumber);
      }
      if (toId != null) {
        _expectValidMermaidStateId(toId, lineNumber);
      }
      if (from == '[*]' && to == '[*]') {
        fail(
          'Invalid Mermaid self-pseudo-state transition "[*] --> [*]" on '
          'line $lineNumber',
        );
      }
      if (from == '[*]' && to != '[*]' && braceDepth == 0) {
        hasEntryArrow = true;
      }
      final label = transition.group(5);
      if (label != null) {
        _validateMermaidTransitionLabel(label.trim(), lineNumber);
      }
      continue;
    }

    final stateDesc = _mermaidStateDescRe.firstMatch(trimmed);
    if (stateDesc != null) {
      _expectValidMermaidStateId(stateDesc.group(1)!, lineNumber);
      final desc = stateDesc.group(2)!.trim();
      _expectNoRawTabOrControl(desc, lineNumber, 'state description');
      if (desc.startsWith('"')) {
        _validateMermaidQuotedText(desc, lineNumber);
      } else if (desc.contains('"')) {
        fail(
          'Unescaped/unbalanced quote in Mermaid state description on line '
          '$lineNumber: $desc',
        );
      }
      continue;
    }

    final stateClass = _mermaidStateClassRe.firstMatch(trimmed);
    if (stateClass != null) {
      _expectValidMermaidStateId(stateClass.group(1)!, lineNumber);
      continue;
    }

    fail(
      'Invalid Mermaid stateDiagram-v2 syntax on line $lineNumber: "$trimmed"',
    );
  }

  if (inMultilineNote) {
    fail('Unclosed multi-line "note ... end note" block in Mermaid diagram');
  }
  if (braceDepth != 0) {
    fail(
      'Unbalanced composite state braces in Mermaid diagram '
      '(remaining open depth: $braceDepth)',
    );
  }
  if (!hasEntryArrow) {
    fail(
      'Mermaid stateDiagram-v2 must contain at least one top-level '
      '"[*] --> <state>" entry arrow',
    );
  }
}

void _expectValidMermaidStateId(String id, int lineNumber) {
  if (_mermaidReservedKeywords.contains(id)) {
    fail(
      'Reserved Mermaid keyword "$id" cannot be used as a state ID on '
      'line $lineNumber',
    );
  }
}

void _expectNoLoneSurrogates(String text, String context) {
  for (var i = 0; i < text.length; i++) {
    final cu = text.codeUnitAt(i);
    if (_isLeadSurrogate(cu)) {
      if (i + 1 < text.length && _isTrailSurrogate(text.codeUnitAt(i + 1))) {
        i++; // Valid astral surrogate pair.
      } else {
        fail(
          '$context contains lone lead UTF-16 surrogate '
          '0x${cu.toRadixString(16).toUpperCase()} at offset $i',
        );
      }
    } else if (_isTrailSurrogate(cu)) {
      fail(
        '$context contains lone trail UTF-16 surrogate '
        '0x${cu.toRadixString(16).toUpperCase()} at offset $i',
      );
    }
  }
}

void _expectNoRawTabOrControl(String text, int lineNumber, String context) {
  for (var i = 0; i < text.length; i++) {
    final cu = text.codeUnitAt(i);
    if (cu < 0x20 || cu == 0x7F) {
      fail(
        'Mermaid $context on line $lineNumber contains raw control character '
        '0x${cu.toRadixString(16).padLeft(2, '0')}',
      );
    }
  }
}

void _validateMermaidQuotedText(String text, int lineNumber) {
  _expectNoRawTabOrControl(text, lineNumber, 'quoted text');
  if (text.length < 2 || !text.startsWith('"')) {
    fail('Unterminated quoted string in Mermaid diagram on line $lineNumber');
  }
  var closed = false;
  var i = 1;
  while (i < text.length) {
    final cu = text.codeUnitAt(i);
    if (cu == 0x5C) {
      if (i + 1 >= text.length) {
        fail(
          'Dangling backslash escape in Mermaid quoted text on line '
          '$lineNumber',
        );
      }
      i += 2;
    } else if (cu == 0x22) {
      if (i == text.length - 1) {
        closed = true;
        break;
      }
      fail(
        'Unescaped interior quote in Mermaid quoted text on line $lineNumber: '
        '$text',
      );
    } else {
      i++;
    }
  }
  if (!closed) {
    fail(
      'Unterminated quoted text in Mermaid diagram on line $lineNumber: $text',
    );
  }
}

void _validateMermaidTransitionLabel(String label, int lineNumber) {
  if (label.isEmpty) {
    fail('Empty Mermaid transition label after ":" on line $lineNumber');
  }
  _expectNoRawTabOrControl(label, lineNumber, 'transition label');
  if (label.startsWith('"')) {
    _validateMermaidQuotedText(label, lineNumber);
    return;
  }
  if (label.contains('"')) {
    fail(
      'Unbalanced/unquoted quote in Mermaid transition label on line '
      '$lineNumber: $label',
    );
  }
  for (var i = 0; i < label.length; i++) {
    final ch = label[i];
    if (ch == '#') {
      final entityMatch = _mermaidEntityRe.matchAsPrefix(label, i);
      if (entityMatch == null) {
        fail(
          'Unquoted Mermaid transition label on line $lineNumber contains '
          'invalid or unescaped "#" entity at offset $i: $label',
        );
      }
      final digits = entityMatch.group(1);
      if (digits != null) {
        final cp = int.tryParse(digits);
        if (cp == null ||
            cp < 1 ||
            cp > 0x10FFFF ||
            (cp >= 0xD800 && cp <= 0xDFFF)) {
          fail(
            'Unquoted Mermaid transition label on line $lineNumber contains '
            'invalid numeric Mermaid entity "${entityMatch.group(0)}" at '
            'offset $i: $label',
          );
        }
      }
      i = entityMatch.end - 1;
      continue;
    }
    if (ch == '%' && i + 1 < label.length && label[i + 1] == '%') {
      fail(
        'Unquoted Mermaid transition label on line $lineNumber contains '
        'unescaped "%%" comment sequence at offset $i: $label',
      );
    }
    if (ch == ':' ||
        ch == ';' ||
        ch == '[' ||
        ch == ']' ||
        ch == '<' ||
        ch == '>' ||
        ch == '{' ||
        ch == '}') {
      fail(
        'Unquoted Mermaid transition label on line $lineNumber contains '
        'Mermaid-breaking punctuation "$ch": $label',
      );
    }
  }
}

// ---------------------------------------------------------------------------
// 6. 15-Bit Surrogate-Safe Dart Table String Validator
// ---------------------------------------------------------------------------

enum _DartTokenKind {
  stringLiteral,
  ident,
  lParen,
  rParen,
  lBrace,
  rBrace,
  semicolon,
  comma,
  at,
  dot,
  other,
}

final class _DartToken {
  _DartToken({
    required this.kind,
    required this.lexeme,
    required this.offset,
    required this.line,
    this.codeUnits,
    this.nestedStrings = const [],
    this.hasInterpolation = false,
  });

  final _DartTokenKind kind;
  final String lexeme;
  final int offset;
  final int line;
  final List<int>? codeUnits;
  final List<_DartToken> nestedStrings;
  final bool hasInterpolation;
  bool isDirective = false;
  bool isScanRuleAnnotation = false;
  bool isSkippedString = false;
}

const _dartReservedWords = <String>{
  'assert',
  'break',
  'case',
  'catch',
  'class',
  'const',
  'continue',
  'default',
  'do',
  'else',
  'enum',
  'extends',
  'false',
  'final',
  'finally',
  'for',
  'if',
  'in',
  'is',
  'new',
  'null',
  'rethrow',
  'return',
  'super',
  'switch',
  'this',
  'throw',
  'true',
  'try',
  'var',
  'void',
  'while',
  'with',
};

final class _DartStringLexer {
  _DartStringLexer(this.source);

  static const int _maxInterpolationDepth = 512;

  final String source;
  var _pos = 0;
  var _line = 1;
  var _interpolationDepth = 0;

  int get _len => source.length;

  List<_DartToken> lexAll() {
    if (_pos < _len && source.codeUnitAt(_pos) == 0xFEFF) {
      _pos++;
    } else if (_pos + 1 < _len &&
        source.codeUnitAt(_pos) == 0x23 &&
        source.codeUnitAt(_pos + 1) == 0x21) {
      _pos += 2;
      while (_pos < _len &&
          source.codeUnitAt(_pos) != 0x0A &&
          source.codeUnitAt(_pos) != 0x0D) {
        _pos++;
      }
    }
    return _lexTokens(stopAtClosingBrace: false);
  }

  List<_DartToken> _lexTokens({required bool stopAtClosingBrace}) {
    final tokens = <_DartToken>[];
    var braceDepth = 0;

    while (_pos < _len) {
      final cu = source.codeUnitAt(_pos);

      // Whitespace and line terminators.
      if (cu == 0x20 || cu == 0x09 || cu == 0x0C) {
        _pos++;
        continue;
      }
      if (cu == 0x0A) {
        _pos++;
        _line++;
        continue;
      }
      if (cu == 0x0D) {
        _pos++;
        if (_pos < _len && source.codeUnitAt(_pos) == 0x0A) _pos++;
        _line++;
        continue;
      }

      // Comments: `//` (terminated by `\n` or bare `\r`) and nested `/* ... */`.
      if (cu == 0x2F && _pos + 1 < _len) {
        final next = source.codeUnitAt(_pos + 1);
        if (next == 0x2F) {
          _pos += 2;
          while (_pos < _len &&
              source.codeUnitAt(_pos) != 0x0A &&
              source.codeUnitAt(_pos) != 0x0D) {
            _pos++;
          }
          continue;
        }
        if (next == 0x2A) {
          _skipNestedBlockComment();
          continue;
        }
      }

      // Raw string literal: `r'...'`, `r"..."`, `r'''...'''`, `r"""..."""`.
      // Preceding-char guard prevents `0r'...'` or `str'...'` from entering raw
      // mode while permitting `'a'r'...'` and `'a'/*c*/r'...'`.
      if (cu == 0x72 &&
          (_pos == 0 || !_isIdentPart(source.codeUnitAt(_pos - 1))) &&
          _pos + 1 < _len &&
          (source.codeUnitAt(_pos + 1) == 0x27 ||
              source.codeUnitAt(_pos + 1) == 0x22)) {
        tokens.add(_lexStringLiteral(isRaw: true));
        continue;
      }

      // Non-raw string literal.
      if (cu == 0x27 || cu == 0x22) {
        tokens.add(_lexStringLiteral(isRaw: false));
        continue;
      }

      // Braces (including `${...}` interpolation termination).
      if (cu == 0x7D) {
        if (stopAtClosingBrace && braceDepth == 0) {
          _pos++;
          return tokens;
        }
        if (braceDepth > 0) braceDepth--;
        tokens.add(
          _DartToken(
            kind: _DartTokenKind.rBrace,
            lexeme: '}',
            offset: _pos,
            line: _line,
          ),
        );
        _pos++;
        continue;
      }
      if (cu == 0x7B) {
        braceDepth++;
        tokens.add(
          _DartToken(
            kind: _DartTokenKind.lBrace,
            lexeme: '{',
            offset: _pos,
            line: _line,
          ),
        );
        _pos++;
        continue;
      }

      // Numeric literals (hex `0x...`, decimals, floats, exponents, `_`
      // separators) are lexed before identifiers so `0x10` does not split and
      // `0r'...'` leaves `'0'` at `_pos - 1`.
      if (_isDigit(cu) ||
          (cu == 0x2E &&
              _pos + 1 < _len &&
              _isDigit(source.codeUnitAt(_pos + 1)))) {
        tokens.add(_lexNumber(cu));
        continue;
      }

      // Identifiers.
      if (_isIdentStart(cu)) {
        final start = _pos;
        final startLine = _line;
        _pos++;
        while (_pos < _len && _isIdentPart(source.codeUnitAt(_pos))) {
          _pos++;
        }
        tokens.add(
          _DartToken(
            kind: _DartTokenKind.ident,
            lexeme: source.substring(start, _pos),
            offset: start,
            line: startLine,
          ),
        );
        continue;
      }

      // Equality operator `==` (used in conditional directive configurations).
      if (cu == 0x3D &&
          _pos + 1 < _len &&
          source.codeUnitAt(_pos + 1) == 0x3D) {
        tokens.add(
          _DartToken(
            kind: _DartTokenKind.other,
            lexeme: '==',
            offset: _pos,
            line: _line,
          ),
        );
        _pos += 2;
        continue;
      }

      // Single-character punctuation.
      final punctKind = switch (cu) {
        0x28 => _DartTokenKind.lParen, // (
        0x29 => _DartTokenKind.rParen, // )
        0x3B => _DartTokenKind.semicolon, // ;
        0x2C => _DartTokenKind.comma, // ,
        0x40 => _DartTokenKind.at, // @
        0x2E => _DartTokenKind.dot, // .
        _ => _DartTokenKind.other,
      };
      tokens.add(
        _DartToken(
          kind: punctKind,
          lexeme: source[_pos],
          offset: _pos,
          line: _line,
        ),
      );
      _pos++;
    }

    if (stopAtClosingBrace) {
      fail('Unterminated string interpolation "\${...}" in Dart code');
    }
    return tokens;
  }

  _DartToken _lexNumber(int firstCu) {
    final start = _pos;
    final startLine = _line;
    if (firstCu == 0x30 &&
        _pos + 1 < _len &&
        (source.codeUnitAt(_pos + 1) == 0x78 ||
            source.codeUnitAt(_pos + 1) == 0x58)) {
      _pos += 2;
      while (_pos < _len &&
          (_isHexDigit(source.codeUnitAt(_pos)) ||
              source.codeUnitAt(_pos) == 0x5F)) {
        _pos++;
      }
    } else {
      if (firstCu == 0x2E) {
        _pos++; // '.'
        while (_pos < _len &&
            (_isDigit(source.codeUnitAt(_pos)) ||
                source.codeUnitAt(_pos) == 0x5F)) {
          _pos++;
        }
      } else {
        while (_pos < _len &&
            (_isDigit(source.codeUnitAt(_pos)) ||
                source.codeUnitAt(_pos) == 0x5F)) {
          _pos++;
        }
        if (_pos + 1 < _len &&
            source.codeUnitAt(_pos) == 0x2E &&
            _isDigit(source.codeUnitAt(_pos + 1))) {
          _pos++; // '.'
          while (_pos < _len &&
              (_isDigit(source.codeUnitAt(_pos)) ||
                  source.codeUnitAt(_pos) == 0x5F)) {
            _pos++;
          }
        }
      }
      if (_pos < _len &&
          (source.codeUnitAt(_pos) == 0x65 ||
              source.codeUnitAt(_pos) == 0x45)) {
        var expPos = _pos + 1;
        if (expPos < _len &&
            (source.codeUnitAt(expPos) == 0x2B ||
                source.codeUnitAt(expPos) == 0x2D)) {
          expPos++;
        }
        if (expPos < _len && _isDigit(source.codeUnitAt(expPos))) {
          _pos = expPos;
          while (_pos < _len &&
              (_isDigit(source.codeUnitAt(_pos)) ||
                  source.codeUnitAt(_pos) == 0x5F)) {
            _pos++;
          }
        }
      }
    }
    return _DartToken(
      kind: _DartTokenKind.other,
      lexeme: source.substring(start, _pos),
      offset: start,
      line: startLine,
    );
  }

  void _skipNestedBlockComment() {
    final startLine = _line;
    var depth = 1;
    _pos += 2;
    while (_pos < _len && depth > 0) {
      final cu = source.codeUnitAt(_pos);
      if (cu == 0x2F &&
          _pos + 1 < _len &&
          source.codeUnitAt(_pos + 1) == 0x2A) {
        depth++;
        _pos += 2;
      } else if (cu == 0x2A &&
          _pos + 1 < _len &&
          source.codeUnitAt(_pos + 1) == 0x2F) {
        depth--;
        _pos += 2;
      } else {
        _advanceLineIfNewline(cu);
        _pos++;
      }
    }
    if (depth != 0) {
      fail(
        'Unterminated block comment in Dart code starting at line $startLine',
      );
    }
  }

  _DartToken _lexStringLiteral({required bool isRaw}) {
    final startOffset = _pos;
    final startLine = _line;
    if (isRaw) _pos++;

    final quote = source.codeUnitAt(_pos);
    final isTriple =
        _pos + 2 < _len &&
        source.codeUnitAt(_pos + 1) == quote &&
        source.codeUnitAt(_pos + 2) == quote;
    _pos += isTriple ? 3 : 1;

    // Strip leading `[ \t]*(\r\n|\n|\r)` immediately following an opening
    // triple quote (both raw and non-raw) per Dart Language Spec §17.7.
    if (isTriple) {
      var ws = _pos;
      while (ws < _len &&
          (source.codeUnitAt(ws) == 0x20 || source.codeUnitAt(ws) == 0x09)) {
        ws++;
      }
      if (ws < _len) {
        final nl = source.codeUnitAt(ws);
        if (nl == 0x0D) {
          _pos = (ws + 1 < _len && source.codeUnitAt(ws + 1) == 0x0A)
              ? ws + 2
              : ws + 1;
          _line++;
        } else if (nl == 0x0A) {
          _pos = ws + 1;
          _line++;
        }
      }
    }

    final codeUnits = <int>[];
    final nestedStrings = <_DartToken>[];
    var hasInterpolation = false;

    while (_pos < _len) {
      final cu = source.codeUnitAt(_pos);

      // Closing delimiter check (earliest 3 consecutive quotes for triple).
      if (cu == quote) {
        if (!isTriple) {
          _pos++;
          return _DartToken(
            kind: _DartTokenKind.stringLiteral,
            lexeme: source.substring(startOffset, _pos),
            offset: startOffset,
            line: startLine,
            codeUnits: codeUnits,
            nestedStrings: nestedStrings,
            hasInterpolation: hasInterpolation,
          );
        }
        if (_pos + 2 < _len &&
            source.codeUnitAt(_pos + 1) == quote &&
            source.codeUnitAt(_pos + 2) == quote) {
          _pos += 3;
          return _DartToken(
            kind: _DartTokenKind.stringLiteral,
            lexeme: source.substring(startOffset, _pos),
            offset: startOffset,
            line: startLine,
            codeUnits: codeUnits,
            nestedStrings: nestedStrings,
            hasInterpolation: hasInterpolation,
          );
        }
      }

      // Unterminated single-line string on raw newline.
      if (!isTriple && (cu == 0x0A || cu == 0x0D)) {
        fail('Unterminated string literal in Dart code at line $startLine');
      }

      if (isRaw) {
        _advanceLineIfNewline(cu);
        codeUnits.add(cu);
        _pos++;
        continue;
      }

      // Non-raw string interpolation `$id` or `${...}`.
      if (cu == 0x24) {
        hasInterpolation = true;
        _pos++;
        if (_pos >= _len) {
          fail(
            'Unterminated string interpolation at EOF in Dart code '
            '(line $startLine)',
          );
        }
        final next = source.codeUnitAt(_pos);
        if (next == 0x7B) {
          _pos++; // consume '{'
          _interpolationDepth++;
          try {
            if (_interpolationDepth > _maxInterpolationDepth) {
              fail(
                'Maximum string interpolation nesting depth '
                '($_maxInterpolationDepth) exceeded at line $_line',
              );
            }
            final exprTokens = _lexTokens(stopAtClosingBrace: true);
            for (final tok in exprTokens) {
              if (tok.kind == _DartTokenKind.stringLiteral) {
                nestedStrings.add(tok);
              }
            }
          } finally {
            _interpolationDepth--;
          }
          continue;
        }
        if (_isIdentStart(next) && next != 0x24) {
          _pos++;
          while (_pos < _len && _isIdentPartNoDollar(source.codeUnitAt(_pos))) {
            _pos++;
          }
          continue;
        }
        fail(
          'Malformed "\$" interpolation in Dart string literal at line $_line',
        );
      }

      // Non-raw string escape sequence `\...`.
      if (cu == 0x5C) {
        _pos++;
        if (_pos >= _len) {
          fail('Unterminated escape sequence in Dart string at line $_line');
        }
        final esc = source.codeUnitAt(_pos);
        switch (esc) {
          case 0x6E: // \n
            codeUnits.add(0x0A);
            _pos++;
          case 0x72: // \r
            codeUnits.add(0x0D);
            _pos++;
          case 0x66: // \f
            codeUnits.add(0x0C);
            _pos++;
          case 0x62: // \b
            codeUnits.add(0x08);
            _pos++;
          case 0x74: // \t
            codeUnits.add(0x09);
            _pos++;
          case 0x76: // \v
            codeUnits.add(0x0B);
            _pos++;
          case 0x78: // \xHH
            _pos++;
            if (_pos + 2 > _len) {
              fail('Malformed \\x escape in Dart string at line $_line');
            }
            final hex = source.substring(_pos, _pos + 2);
            codeUnits.add(_parseHexExact(hex, 2, '\\x'));
            _pos += 2;
          case 0x75: // \uHHHH or \u{H...}
            _pos++;
            if (_pos < _len && source.codeUnitAt(_pos) == 0x7B) {
              _pos++; // '{'
              final hexStart = _pos;
              while (_pos < _len) {
                final c = source.codeUnitAt(_pos);
                if (c == 0x7D || c == 0x0A || c == 0x0D) break;
                _pos++;
              }
              if (_pos >= _len || source.codeUnitAt(_pos) != 0x7D) {
                fail(
                  'Unterminated \\u{...} escape in Dart string at line $_line',
                );
              }
              final hex = source.substring(hexStart, _pos);
              _pos++; // '}'
              if (hex.isEmpty || hex.length > 6 || !_isAllHex(hex)) {
                fail(
                  'Malformed \\u{$hex} escape in Dart string at line $_line',
                );
              }
              final cp = int.parse(hex, radix: 16);
              if (cp < 0 || cp > 0x10FFFF) {
                fail(
                  'Unicode escape \\u{$hex} out of range (max 0x10FFFF) '
                  'at line $_line',
                );
              }
              if (cp <= 0xFFFF) {
                codeUnits.add(cp);
              } else {
                // Expand astral code point into UTF-16 surrogate pair.
                final adjusted = cp - 0x10000;
                codeUnits.add(0xD800 + (adjusted >> 10));
                codeUnits.add(0xDC00 + (adjusted & 0x3FF));
              }
            } else {
              if (_pos + 4 > _len) {
                fail('Malformed \\uHHHH escape in Dart string at line $_line');
              }
              final hex = source.substring(_pos, _pos + 4);
              codeUnits.add(_parseHexExact(hex, 4, '\\u'));
              _pos += 4;
            }
          default:
            if (!isTriple && (esc == 0x0A || esc == 0x0D)) {
              fail(
                'Unterminated escape before newline in Dart string at '
                'line $_line',
              );
            }
            _advanceLineIfNewline(esc);
            codeUnits.add(esc);
            _pos++;
        }
        continue;
      }

      _advanceLineIfNewline(cu);
      codeUnits.add(cu);
      _pos++;
    }

    fail(
      'Unterminated string literal in Dart code starting at line $startLine',
    );
  }

  void _advanceLineIfNewline(int cu) {
    if (cu == 0x0A) {
      _line++;
    } else if (cu == 0x0D &&
        (_pos + 1 >= _len || source.codeUnitAt(_pos + 1) != 0x0A)) {
      _line++;
    }
  }

  int _parseHexExact(String hex, int expectedLen, String prefix) {
    if (hex.length != expectedLen || !_isAllHex(hex)) {
      fail('Malformed $prefix$hex escape in Dart string at line $_line');
    }
    return int.parse(hex, radix: 16);
  }

  static bool _isDigit(int cu) => cu >= 0x30 && cu <= 0x39;

  static bool _isHexDigit(int cu) =>
      (cu >= 0x30 && cu <= 0x39) ||
      (cu >= 0x41 && cu <= 0x46) ||
      (cu >= 0x61 && cu <= 0x66);

  static bool _isAllHex(String s) {
    for (var i = 0; i < s.length; i++) {
      if (!_isHexDigit(s.codeUnitAt(i))) return false;
    }
    return true;
  }

  static bool _isIdentStart(int cu) =>
      (cu >= 0x41 && cu <= 0x5A) ||
      (cu >= 0x61 && cu <= 0x7A) ||
      cu == 0x5F ||
      cu == 0x24;

  static bool _isIdentPart(int cu) => _isIdentStart(cu) || _isDigit(cu);

  static bool _isIdentPartNoDollar(int cu) => cu != 0x24 && _isIdentPart(cu);
}

int? _skipBalancedTypeArgs(List<_DartToken> tokens, int start) {
  if (start >= tokens.length || tokens[start].lexeme != '<') return null;
  final stack = <String>['<'];
  var k = start + 1;
  while (k < tokens.length && stack.isNotEmpty) {
    final tok = tokens[k];
    if (tok.kind == _DartTokenKind.semicolon) {
      return null;
    }
    if (tok.lexeme == '<') {
      stack.add('<');
    } else if (tok.kind == _DartTokenKind.lParen) {
      stack.add('(');
    } else if (tok.kind == _DartTokenKind.lBrace) {
      stack.add('{');
    } else if (tok.lexeme == '>') {
      if (stack.last != '<') return null;
      stack.removeLast();
    } else if (tok.kind == _DartTokenKind.rParen) {
      if (stack.last != '(') return null;
      stack.removeLast();
    } else if (tok.kind == _DartTokenKind.rBrace) {
      if (stack.last != '{') return null;
      stack.removeLast();
    }
    k++;
  }
  return stack.isEmpty ? k : null;
}

int? _skipBalancedParensNoSemi(List<_DartToken> tokens, int start) {
  if (start >= tokens.length || tokens[start].kind != _DartTokenKind.lParen) {
    return null;
  }
  final stack = <String>['('];
  var k = start + 1;
  while (k < tokens.length && stack.isNotEmpty) {
    final tok = tokens[k];
    if (tok.kind == _DartTokenKind.semicolon) {
      return null;
    }
    if (tok.kind == _DartTokenKind.lParen) {
      stack.add('(');
    } else if (tok.kind == _DartTokenKind.lBrace) {
      stack.add('{');
    } else if (tok.kind == _DartTokenKind.rParen) {
      if (stack.last != '(') return null;
      stack.removeLast();
    } else if (tok.kind == _DartTokenKind.rBrace) {
      if (stack.last != '{') return null;
      stack.removeLast();
    }
    k++;
  }
  return stack.isEmpty ? k : null;
}

int? _skipMetadataAnnotation(List<_DartToken> tokens, int start) {
  if (start >= tokens.length || tokens[start].kind != _DartTokenKind.at) {
    return null;
  }
  var k = start + 1;
  if (k >= tokens.length ||
      tokens[k].kind != _DartTokenKind.ident ||
      _dartReservedWords.contains(tokens[k].lexeme)) {
    return null;
  }
  k++;
  if (k + 1 < tokens.length &&
      tokens[k].kind == _DartTokenKind.dot &&
      tokens[k + 1].kind == _DartTokenKind.ident &&
      (tokens[k + 1].lexeme == 'new' ||
          !_dartReservedWords.contains(tokens[k + 1].lexeme))) {
    k += 2;
  }
  if (k < tokens.length && tokens[k].lexeme == '<') {
    final afterTypeArgs = _skipBalancedTypeArgs(tokens, k);
    if (afterTypeArgs == null) return null;
    k = afterTypeArgs;
  }
  if (k + 1 < tokens.length &&
      tokens[k].kind == _DartTokenKind.dot &&
      tokens[k + 1].kind == _DartTokenKind.ident &&
      (tokens[k + 1].lexeme == 'new' ||
          !_dartReservedWords.contains(tokens[k + 1].lexeme))) {
    k += 2;
  }
  if (k < tokens.length && tokens[k].kind == _DartTokenKind.lParen) {
    final afterArgs = _skipBalancedParensNoSemi(tokens, k);
    if (afterArgs == null) return null;
    k = afterArgs;
  }
  return k;
}

int? _parseDirectiveUri(List<_DartToken> tokens, int start) {
  var k = start;
  while (k < tokens.length && tokens[k].kind == _DartTokenKind.stringLiteral) {
    if (tokens[k].hasInterpolation) return null;
    k++;
  }
  return k > start ? k : null;
}

int? _parseDottedName(List<_DartToken> tokens, int start) {
  if (start >= tokens.length ||
      tokens[start].kind != _DartTokenKind.ident ||
      _dartReservedWords.contains(tokens[start].lexeme)) {
    return null;
  }
  var k = start + 1;
  while (k + 1 < tokens.length &&
      tokens[k].kind == _DartTokenKind.dot &&
      tokens[k + 1].kind == _DartTokenKind.ident &&
      !_dartReservedWords.contains(tokens[k + 1].lexeme)) {
    k += 2;
  }
  return k;
}

void _markTopLevelDirectives(List<_DartToken> tokens) {
  var i = 0;
  while (i < tokens.length) {
    if (tokens[i].kind == _DartTokenKind.at) {
      final afterMeta = _skipMetadataAnnotation(tokens, i);
      if (afterMeta == null) break;
      i = afterMeta;
      continue;
    }

    if (tokens[i].kind != _DartTokenKind.ident) break;
    final lexeme = tokens[i].lexeme;
    int? end;

    if (lexeme == 'library') {
      var k = i + 1;
      if (k < tokens.length && tokens[k].kind != _DartTokenKind.semicolon) {
        final afterName = _parseDottedName(tokens, k);
        if (afterName == null) break;
        k = afterName;
      }
      if (k >= tokens.length || tokens[k].kind != _DartTokenKind.semicolon) {
        break;
      }
      end = k + 1;
    } else if (lexeme == 'import' || lexeme == 'export') {
      final isImport = lexeme == 'import';
      final afterUri = _parseDirectiveUri(tokens, i + 1);
      if (afterUri == null) break;
      var k = afterUri;

      var valid = true;
      while (k < tokens.length &&
          tokens[k].kind == _DartTokenKind.ident &&
          tokens[k].lexeme == 'if') {
        k++;
        if (k >= tokens.length || tokens[k].kind != _DartTokenKind.lParen) {
          valid = false;
          break;
        }
        k++;
        final afterName = _parseDottedName(tokens, k);
        if (afterName == null) {
          valid = false;
          break;
        }
        k = afterName;
        if (k < tokens.length && tokens[k].lexeme == '==') {
          k++;
          final afterCondUri = _parseDirectiveUri(tokens, k);
          if (afterCondUri == null) {
            valid = false;
            break;
          }
          k = afterCondUri;
        }
        if (k >= tokens.length || tokens[k].kind != _DartTokenKind.rParen) {
          valid = false;
          break;
        }
        k++;
        final afterAltUri = _parseDirectiveUri(tokens, k);
        if (afterAltUri == null) {
          valid = false;
          break;
        }
        k = afterAltUri;
      }
      if (!valid) break;

      if (isImport &&
          k < tokens.length &&
          tokens[k].kind == _DartTokenKind.ident) {
        if (tokens[k].lexeme == 'deferred') {
          if (k + 2 >= tokens.length ||
              tokens[k + 1].kind != _DartTokenKind.ident ||
              tokens[k + 1].lexeme != 'as' ||
              tokens[k + 2].kind != _DartTokenKind.ident ||
              _dartReservedWords.contains(tokens[k + 2].lexeme)) {
            break;
          }
          k += 3;
        } else if (tokens[k].lexeme == 'as') {
          if (k + 1 >= tokens.length ||
              tokens[k + 1].kind != _DartTokenKind.ident ||
              _dartReservedWords.contains(tokens[k + 1].lexeme)) {
            break;
          }
          k += 2;
        }
      }

      while (k < tokens.length &&
          tokens[k].kind == _DartTokenKind.ident &&
          (tokens[k].lexeme == 'show' || tokens[k].lexeme == 'hide')) {
        k++;
        if (k >= tokens.length ||
            tokens[k].kind != _DartTokenKind.ident ||
            _dartReservedWords.contains(tokens[k].lexeme)) {
          valid = false;
          break;
        }
        k++;
        while (k < tokens.length && tokens[k].kind == _DartTokenKind.comma) {
          k++;
          if (k >= tokens.length ||
              tokens[k].kind != _DartTokenKind.ident ||
              _dartReservedWords.contains(tokens[k].lexeme)) {
            valid = false;
            break;
          }
          k++;
        }
        if (!valid) break;
      }
      if (!valid) break;

      if (k >= tokens.length || tokens[k].kind != _DartTokenKind.semicolon) {
        break;
      }
      end = k + 1;
    } else if (lexeme == 'part') {
      var k = i + 1;
      if (k < tokens.length &&
          tokens[k].kind == _DartTokenKind.ident &&
          tokens[k].lexeme == 'of') {
        k++;
        final afterTarget =
            _parseDirectiveUri(tokens, k) ?? _parseDottedName(tokens, k);
        if (afterTarget == null) break;
        k = afterTarget;
      } else {
        final afterUri = _parseDirectiveUri(tokens, k);
        if (afterUri == null) break;
        k = afterUri;
      }
      if (k >= tokens.length || tokens[k].kind != _DartTokenKind.semicolon) {
        break;
      }
      end = k + 1;
    } else {
      break;
    }

    for (var m = i; m < end; m++) {
      tokens[m].isDirective = true;
      if (tokens[m].kind == _DartTokenKind.stringLiteral) {
        tokens[m].isSkippedString = true;
      }
    }
    i = end;
  }
}

void _markScanRuleAnnotations(List<_DartToken> tokens) {
  bool isPrefixIdent(_DartToken tok) =>
      tok.kind == _DartTokenKind.ident &&
      tok.lexeme != 'ScanRule' &&
      !_dartReservedWords.contains(tok.lexeme);

  for (var i = 0; i < tokens.length; i++) {
    if (tokens[i].isDirective || tokens[i].kind != _DartTokenKind.at) {
      continue;
    }

    int? lParenIdx;
    // Pattern 1: @ScanRule(
    if (i + 2 < tokens.length &&
        tokens[i + 1].kind == _DartTokenKind.ident &&
        tokens[i + 1].lexeme == 'ScanRule' &&
        tokens[i + 2].kind == _DartTokenKind.lParen) {
      lParenIdx = i + 2;
    }
    // Pattern 2: @ScanRule.string(
    else if (i + 4 < tokens.length &&
        tokens[i + 1].kind == _DartTokenKind.ident &&
        tokens[i + 1].lexeme == 'ScanRule' &&
        tokens[i + 2].kind == _DartTokenKind.dot &&
        tokens[i + 3].kind == _DartTokenKind.ident &&
        tokens[i + 3].lexeme == 'string' &&
        tokens[i + 4].kind == _DartTokenKind.lParen) {
      lParenIdx = i + 4;
    }
    // Pattern 3: @<prefix>.ScanRule(
    else if (i + 4 < tokens.length &&
        isPrefixIdent(tokens[i + 1]) &&
        tokens[i + 2].kind == _DartTokenKind.dot &&
        tokens[i + 3].kind == _DartTokenKind.ident &&
        tokens[i + 3].lexeme == 'ScanRule' &&
        tokens[i + 4].kind == _DartTokenKind.lParen) {
      lParenIdx = i + 4;
    }
    // Pattern 4: @<prefix>.ScanRule.string(
    else if (i + 6 < tokens.length &&
        isPrefixIdent(tokens[i + 1]) &&
        tokens[i + 2].kind == _DartTokenKind.dot &&
        tokens[i + 3].kind == _DartTokenKind.ident &&
        tokens[i + 3].lexeme == 'ScanRule' &&
        tokens[i + 4].kind == _DartTokenKind.dot &&
        tokens[i + 5].kind == _DartTokenKind.ident &&
        tokens[i + 5].lexeme == 'string' &&
        tokens[i + 6].kind == _DartTokenKind.lParen) {
      lParenIdx = i + 6;
    }

    if (lParenIdx == null) continue;

    for (var m = i; m <= lParenIdx; m++) {
      tokens[m].isScanRuleAnnotation = true;
    }

    var parenDepth = 1;
    var nestedCallDepth = 0;
    final parenWasCall = <bool>[];
    var j = lParenIdx + 1;
    for (; j < tokens.length && parenDepth > 0; j++) {
      final tok = tokens[j];
      if (tok.kind == _DartTokenKind.semicolon ||
          tok.kind == _DartTokenKind.lBrace ||
          tok.kind == _DartTokenKind.rBrace) {
        fail(
          'Unterminated @ScanRule annotation in Dart code starting at line '
          '${tokens[i].line} (unexpected "${tok.lexeme}" at line ${tok.line})',
        );
      }
      tok.isScanRuleAnnotation = true;
      if (tok.kind == _DartTokenKind.lParen) {
        final prev = tokens[j - 1];
        final isCall =
            prev.kind == _DartTokenKind.ident ||
            prev.lexeme == '>' ||
            prev.kind == _DartTokenKind.rParen ||
            prev.lexeme == ']';
        parenWasCall.add(isCall);
        if (isCall) nestedCallDepth++;
        parenDepth++;
      } else if (tok.kind == _DartTokenKind.rParen) {
        parenDepth--;
        if (parenDepth > 0) {
          final wasCall = parenWasCall.removeLast();
          if (wasCall) nestedCallDepth--;
        }
      } else if (tok.kind == _DartTokenKind.stringLiteral &&
          !tok.hasInterpolation &&
          nestedCallDepth == 0) {
        tok.isSkippedString = true;
      }
    }

    if (parenDepth != 0) {
      fail(
        'Unterminated @ScanRule annotation in Dart code starting at line '
        '${tokens[i].line}',
      );
    }
    i = j - 1;
  }
}

/// Validates that emitted `table` mode Dart code references `ScannerTable` and
/// that every UTF-16 code unit of every non-directive, non-`@ScanRule` string
/// literal is strictly 15-bit surrogate-safe (`0x0000 <= cu <= 0x7FFF`).
///
/// Lexes Dart comments (`//` and nested `/* ... */`) and all 8 Dart string
/// literal forms (single/double/triple, raw/non-raw, Dart escape sequences,
/// and recursive `${...}` / `$ident` interpolations). Skips ONLY top-level
/// directive URI strings (`import`, `export`, `part`, `part of`) and direct
/// non-interpolated `@ScanRule` / `@ScanRule.string` annotation argument
/// literals.
void expectSurrogateSafe15BitDartTables(String dartCode) {
  final tokens = _DartStringLexer(dartCode).lexAll();
  _markTopLevelDirectives(tokens);
  _markScanRuleAnnotations(tokens);

  var hasScannerTable = false;
  var validatedCount = 0;

  bool isSymbolLiteralIdent(int idx) {
    var k = idx;
    while (k >= 2 &&
        tokens[k - 1].kind == _DartTokenKind.dot &&
        tokens[k - 2].kind == _DartTokenKind.ident) {
      k -= 2;
    }
    return k > 0 && tokens[k - 1].lexeme == '#';
  }

  void validateStringToken(_DartToken tok, {required bool countLiteral}) {
    if (countLiteral) validatedCount++;
    final units = tok.codeUnits!;
    for (var idx = 0; idx < units.length; idx++) {
      final cu = units[idx];
      if (cu < 0 || cu > 0x7FFF) {
        final hex = '0x${cu.toRadixString(16).toUpperCase().padLeft(4, '0')}';
        final classification = (cu >= 0xD800 && cu <= 0xDFFF)
            ? 'UTF-16 surrogate'
            : 'high BMP (> 0x7FFF)';
        fail(
          'Dart table string literal at line ${tok.line} (offset '
          '${tok.offset}) contains invalid 15-bit code unit $hex at string '
          'index $idx ($classification; must satisfy 0x0000 <= cu <= 0x7FFF)',
        );
      }
    }
    for (final nested in tok.nestedStrings) {
      validateStringToken(nested, countLiteral: countLiteral);
    }
  }

  for (var i = 0; i < tokens.length; i++) {
    final tok = tokens[i];
    if (!tok.isDirective &&
        !tok.isScanRuleAnnotation &&
        tok.kind == _DartTokenKind.ident &&
        tok.lexeme == 'ScannerTable' &&
        !isSymbolLiteralIdent(i)) {
      hasScannerTable = true;
    }
    if (tok.kind == _DartTokenKind.stringLiteral && !tok.isSkippedString) {
      validateStringToken(
        tok,
        countLiteral: !tok.isDirective && !tok.isScanRuleAnnotation,
      );
    }
  }

  if (!hasScannerTable) {
    fail(
      'Expected Dart table code to reference ScannerTable outside comments, '
      'string literals, directives, and @ScanRule annotations',
    );
  }
  if (validatedCount == 0) {
    fail(
      'Expected at least one non-directive Dart table string literal to '
      'validate, but found none',
    );
  }
}

final RegExp _base64AsciiOnlyRe = RegExp(r'^[A-Za-z0-9+/=]*$');

/// Validates that emitted `table` mode Dart code constructs `ScannerTable` via
/// `decodeScannerTable('...')` using pure printable ASCII Base64 literals with
/// zero `\u` or `\x` escapes and even decoded byte lengths.
void expectBase64DartTables(String dartCode) {
  expectSurrogateSafe15BitDartTables(dartCode);
  expect(
    dartCode,
    contains('decodeScannerTable('),
    reason: 'Expected Dart table code to decode tables via decodeScannerTable',
  );

  final tokens = _DartStringLexer(dartCode).lexAll();
  _markTopLevelDirectives(tokens);
  _markScanRuleAnnotations(tokens);

  var base64ChunkCount = 0;
  for (final tok in tokens) {
    if (tok.kind != _DartTokenKind.stringLiteral ||
        tok.isSkippedString ||
        tok.isDirective ||
        tok.isScanRuleAnnotation) {
      continue;
    }
    base64ChunkCount++;
    expect(
      tok.lexeme,
      isNot(contains(r'\u')),
      reason: 'Table string literal at line ${tok.line} must not use \\u',
    );
    expect(
      tok.lexeme,
      isNot(contains(r'\x')),
      reason: 'Table string literal at line ${tok.line} must not use \\x',
    );
    final decodedStr = String.fromCharCodes(tok.codeUnits!);
    expect(
      _base64AsciiOnlyRe.hasMatch(decodedStr),
      isTrue,
      reason:
          'Table string literal at line ${tok.line} is not pure Base64 ASCII: '
          '"$decodedStr"',
    );
  }
  expect(base64ChunkCount, greaterThan(0));
}

// ---------------------------------------------------------------------------
// 7. SourceSpanFormatException Assertion Helper
// ---------------------------------------------------------------------------

/// Runs [action] and asserts that it throws a [SourceSpanFormatException],
/// optionally checking span offset, span length, and message content.
void expectSourceSpanFormatException(
  void Function() action, {
  int? expectedOffset,
  int? expectedLength,
  Object? messageContains,
}) {
  SourceSpanFormatException? caught;
  expect(
    () {
      try {
        action();
      } on SourceSpanFormatException catch (e) {
        caught = e;
        rethrow;
      }
    },
    throwsA(isA<SourceSpanFormatException>()),
  );

  final exception = caught!;
  if (expectedOffset != null) {
    expect(
      exception.span,
      isNotNull,
      reason: 'Expected SourceSpanFormatException to carry a non-null span',
    );
    expect(
      exception.span!.start.offset,
      equals(expectedOffset),
      reason:
          'Unexpected SourceSpanFormatException offset for message: '
          '"${exception.message}"',
    );
  }
  if (expectedLength != null) {
    expect(
      exception.span,
      isNotNull,
      reason: 'Expected SourceSpanFormatException to carry a non-null span',
    );
    expect(
      exception.span!.length,
      equals(expectedLength),
      reason:
          'Unexpected SourceSpanFormatException span length for message: '
          '"${exception.message}"',
    );
  }
  if (messageContains != null) {
    expect(
      exception.message,
      messageContains is Matcher ? messageContains : contains(messageContains),
      reason: 'Unexpected SourceSpanFormatException message',
    );
  }
}

// ---------------------------------------------------------------------------
// 8. RegExp.matchAsPrefix Differential Oracle
// ---------------------------------------------------------------------------

/// Immutable snapshot of a `dart:core` `RegExp.matchAsPrefix` match result.
final class RegExpOracleResult {
  /// Creates an oracle match result.
  const RegExpOracleResult({
    required this.start,
    required this.end,
    required this.text,
    this.groups = const [],
    this.namedGroups = const {},
  });

  /// Runs `RegExp(pattern, ...).matchAsPrefix(input, start)` and wraps the
  /// result, returning `null` if there is no prefix match.
  static RegExpOracleResult? matchAsPrefix(
    String pattern,
    String input,
    int start, {
    bool unicode = true,
    bool caseSensitive = true,
    bool multiLine = false,
    bool dotAll = false,
  }) {
    final re = RegExp(
      pattern,
      unicode: unicode,
      caseSensitive: caseSensitive,
      multiLine: multiLine,
      dotAll: dotAll,
    );
    final raw = re.matchAsPrefix(input, start);
    if (raw == null) return null;
    final match = raw as RegExpMatch;
    return RegExpOracleResult(
      start: match.start,
      end: match.end,
      text: input.substring(match.start, match.end),
      groups: List<String?>.unmodifiable(
        Iterable<String?>.generate(
          match.groupCount,
          (i) => match.group(i + 1),
        ),
      ),
      namedGroups: Map<String, String?>.unmodifiable(<String, String?>{
        for (final name in match.groupNames) name: match.namedGroup(name),
      }),
    );
  }

  /// Inclusive UTF-16 code-unit start offset.
  final int start;

  /// Exclusive UTF-16 code-unit end offset.
  final int end;

  /// Matched substring `input.substring(start, end)`.
  final String text;

  /// Zero-indexed numbered capture texts for groups `1..groupCount`.
  final List<String?> groups;

  /// Named capture texts keyed by group name (`null` if unmatched).
  final Map<String, String?> namedGroups;

  @override
  bool operator ==(Object other) {
    if (identical(this, other)) return true;
    if (other is! RegExpOracleResult) return false;
    if (start != other.start || end != other.end || text != other.text) {
      return false;
    }
    if (groups.length != other.groups.length) return false;
    for (var i = 0; i < groups.length; i++) {
      if (groups[i] != other.groups[i]) return false;
    }
    if (namedGroups.length != other.namedGroups.length) return false;
    for (final entry in namedGroups.entries) {
      if (!other.namedGroups.containsKey(entry.key) ||
          other.namedGroups[entry.key] != entry.value) {
        return false;
      }
    }
    return true;
  }

  @override
  int get hashCode => Object.hash(
    start,
    end,
    text,
    Object.hashAll(groups),
    Object.hashAllUnordered(
      namedGroups.entries.map((e) => Object.hash(e.key, e.value)),
    ),
  );

  @override
  String toString() =>
      'RegExpOracleResult(start: $start, end: $end, text: ${jsonEncode(text)}, '
      'groups: $groups, namedGroups: $namedGroups)';
}

/// Compares [actual] against `dart:core` `RegExp.matchAsPrefix` for [pattern]
/// on [input] at [start].
///
/// Verifies nullability parity, exact `(start, end)`, capture count, `null` vs
/// `""` parity, sound span bounds `actual.start <= s <= e <= input.length`
/// (allowing captures inside trailing lookahead `r1(?=r2)` where
/// `e > actual.end`), substring equality, named capture key/value parity, and
/// that every non-null named capture span matches a numbered capture span in
/// `actual.captures`.
void expectMatchesRegExpOracle(
  String pattern,
  String input,
  int start,
  E2eIrMatch? actual, {
  bool unicode = true,
  bool caseSensitive = true,
  bool multiLine = false,
  bool dotAll = false,
}) {
  final oracle = RegExpOracleResult.matchAsPrefix(
    pattern,
    input,
    start,
    unicode: unicode,
    caseSensitive: caseSensitive,
    multiLine: multiLine,
    dotAll: dotAll,
  );
  final desc =
      'pattern=${jsonEncode(pattern)} input=${jsonEncode(input)} start=$start '
      '(u=$unicode, cs=$caseSensitive, m=$multiLine, s=$dotAll)';

  if (oracle == null) {
    expect(actual, isNull, reason: 'Expected no match for $desc');
    return;
  }

  expect(actual, isNotNull, reason: 'Expected match $oracle for $desc');
  final match = actual!;

  expect(match.start, equals(oracle.start), reason: 'Start mismatch for $desc');
  expect(match.end, equals(oracle.end), reason: 'End mismatch for $desc');
  expect(
    match.start,
    inInclusiveRange(0, input.length),
    reason: 'Match start out of bounds for $desc',
  );
  expect(
    match.end,
    inInclusiveRange(match.start, input.length),
    reason: 'Match end out of bounds for $desc',
  );
  expect(
    match.captures.length,
    equals(oracle.groups.length),
    reason: 'Capture group count mismatch for $desc',
  );

  for (var i = 0; i < oracle.groups.length; i++) {
    final expectedText = oracle.groups[i];
    final span = match.captures[i];
    if (expectedText == null) {
      expect(
        span,
        isNull,
        reason: 'Expected group ${i + 1} to be null for $desc',
      );
    } else {
      expect(
        span,
        isNotNull,
        reason:
            'Expected group ${i + 1} to capture ${jsonEncode(expectedText)} '
            'for $desc',
      );
      final (s, e) = span!;
      expect(
        s,
        greaterThanOrEqualTo(match.start),
        reason: 'Group ${i + 1} start $s < match.start ${match.start} ($desc)',
      );
      expect(
        e,
        greaterThanOrEqualTo(s),
        reason: 'Group ${i + 1} end $e < start $s ($desc)',
      );
      expect(
        e,
        lessThanOrEqualTo(input.length),
        reason: 'Group ${i + 1} end $e > input.length ${input.length} ($desc)',
      );
      expect(
        input.substring(s, e),
        equals(expectedText),
        reason: 'Group ${i + 1} text mismatch for $desc',
      );
    }
  }

  expect(
    match.namedCaptures.keys.toSet(),
    equals(oracle.namedGroups.keys.toSet()),
    reason: 'Named capture key set mismatch for $desc',
  );
  final remainingCaptureSpans = List<(int, int)?>.of(match.captures);
  for (final entry in oracle.namedGroups.entries) {
    final name = entry.key;
    final expectedText = entry.value;
    final span = match.namedCaptures[name];
    if (expectedText == null) {
      expect(
        span,
        isNull,
        reason: 'Expected named capture "$name" to be null for $desc',
      );
    } else {
      expect(
        span,
        isNotNull,
        reason:
            'Expected named capture "$name" to capture '
            '${jsonEncode(expectedText)} for $desc',
      );
      final (s, e) = span!;
      expect(
        s,
        greaterThanOrEqualTo(match.start),
        reason:
            'Named capture "$name" start $s < match.start ${match.start} '
            '($desc)',
      );
      expect(
        e,
        greaterThanOrEqualTo(s),
        reason: 'Named capture "$name" end $e < start $s ($desc)',
      );
      expect(
        e,
        lessThanOrEqualTo(input.length),
        reason:
            'Named capture "$name" end $e > input.length ${input.length} '
            '($desc)',
      );
      expect(
        input.substring(s, e),
        equals(expectedText),
        reason: 'Named capture "$name" text mismatch for $desc',
      );
      final captureIdx = remainingCaptureSpans.indexOf(span);
      if (captureIdx < 0) {
        fail(
          'Named capture "$name" span $span does not match any numbered '
          'capture span in ${match.captures} for $desc',
        );
      }
      remainingCaptureSpans.removeAt(captureIdx);
    }
  }
}

// ---------------------------------------------------------------------------
// 9. Workspace Paths & Subprocess Execution Helpers
// ---------------------------------------------------------------------------

/// Captured result of an external Dart / CLI / `build_runner` subprocess.
final class E2eProcessResult {
  /// Creates a process result snapshot.
  const E2eProcessResult({
    required this.exitCode,
    required this.stdout,
    required this.stderr,
    this.generatedFiles = const {},
  });

  /// Process exit code (`0` indicates success).
  final int exitCode;

  /// Decoded UTF-8 standard output.
  final String stdout;

  /// Decoded UTF-8 standard error.
  final String stderr;

  /// Relative POSIX path (e.g. `lib/foo.g.dart`) to UTF-8 contents of
  /// generated files, populated by
  /// [E2eWorkspacePaths.runTempBuildRunnerProject].
  final Map<String, String> generatedFiles;

  /// Whether [exitCode] is `0`.
  bool get succeeded => exitCode == 0;

  @override
  String toString() =>
      'E2eProcessResult(exitCode: $exitCode, '
      'stdout: ${stdout.length} chars, '
      'stderr: ${stderr.length} chars, '
      'generatedFiles: ${generatedFiles.keys.toList()})';
}

/// Combined outcome of building and executing an isolated temporary Dart
/// package via `build_runner`.
final class E2eTempPackageResult {
  /// Creates a temporary package build-and-execute result.
  const E2eTempPackageResult({
    required this.pubGetResult,
    required this.buildResult,
    required this.generatedFiles,
    this.runResult,
  });

  /// Outcome of `dart pub get` inside the temporary package.
  final E2eProcessResult pubGetResult;

  /// Outcome of `dart run build_runner build` inside the temporary package.
  final E2eProcessResult buildResult;

  /// Generated `*.g.dart` files outside `.dart_tool/`, keyed by POSIX relative
  /// paths.
  final Map<String, String> generatedFiles;

  /// Outcome of executing the entry script, or `null` if `pub get` or
  /// `build_runner` failed before execution started.
  final E2eProcessResult? runResult;

  /// Whether `pub get`, `build_runner`, and the entry script all exited `0`.
  bool get succeeded =>
      pubGetResult.succeeded &&
      buildResult.succeeded &&
      (runResult?.succeeded ?? false);

  @override
  String toString() =>
      'E2eTempPackageResult(pubGet: ${pubGetResult.exitCode}, '
      'build: ${buildResult.exitCode}, '
      'run: ${runResult?.exitCode}, '
      'generatedFiles: ${generatedFiles.keys.toList()})';
}

/// Resolves workspace directories and runs isolated Dart, CLI, Unicode table
/// check, and `build_runner` subprocesses for E2E tests.
final class E2eWorkspacePaths {
  E2eWorkspacePaths._();

  /// Package name generated in `pubspec.yaml` by [runTempBuildRunnerProject]
  /// and [runTempBuildAndExecute] when the caller does not supply a custom
  /// `pubspec.yaml`.
  ///
  /// Entry scripts passed to [runTempBuildAndExecute] (written to
  /// `bin/main.dart`) can import libraries from `libFiles` via
  /// `package:$tempPackageName/...`.
  static const String tempPackageName = 're2dart_e2e_temp';

  static final _workspaceKeyRe = RegExp(r'^workspace\s*:', multiLine: true);
  static final _re2dartWorkspaceEntryRe = RegExp(
    r'^\s*-\s*re2dart/?\s*$',
    multiLine: true,
  );

  /// Resolves the `google/dart-neats` repository root directory regardless of
  /// the current working directory.
  ///
  /// Checks `RE2DART_WORKSPACE_ROOT` first, then walks upward from
  /// [Directory.current] and [Platform.script] (when `scheme == 'file'`).
  static String get workspaceRoot {
    final envRoot = Platform.environment['RE2DART_WORKSPACE_ROOT'];
    if (envRoot != null && envRoot.isNotEmpty) {
      final canonical = p.canonicalize(envRoot);
      if (Directory(canonical).existsSync()) {
        return canonical;
      }
    }

    final candidates = <String>[p.canonicalize(Directory.current.path)];
    if (Platform.script.scheme == 'file') {
      candidates.add(p.canonicalize(p.dirname(Platform.script.toFilePath())));
    }

    for (final startDir in candidates) {
      var dir = startDir;
      while (true) {
        if (_isWorkspaceRoot(dir)) {
          return dir;
        }
        final parent = p.dirname(dir);
        if (parent == dir) break;
        dir = parent;
      }
    }

    throw StateError(
      'Could not locate dart-neats workspace root from '
      '${Directory.current.path}',
    );
  }

  static bool _isWorkspaceRoot(String dir) {
    final pubspecFile = File(p.join(dir, 'pubspec.yaml'));
    if (!pubspecFile.existsSync()) return false;

    if (Directory(p.join(dir, 're2dart')).existsSync()) {
      return true;
    }
    try {
      final content = pubspecFile.readAsStringSync();
      return _workspaceKeyRe.hasMatch(content) &&
          _re2dartWorkspaceEntryRe.hasMatch(content);
    } on FileSystemException {
      return false;
    }
  }

  /// Path to the `re2dart/` package directory.
  static String get re2dartPackageDir => p.join(workspaceRoot, 're2dart');

  /// Path to the host package directory (`re2dart/`).
  static String get e2ePackageDir => re2dartPackageDir;

  /// Path to the workspace or package `package_config.json`.
  static String get e2ePackageConfigPath {
    final rootConfig = p.join(
      workspaceRoot,
      '.dart_tool',
      'package_config.json',
    );
    if (File(rootConfig).existsSync()) {
      return rootConfig;
    }
    return p.join(re2dartPackageDir, '.dart_tool', 'package_config.json');
  }

  static String? _resolvePackageConfigPath() {
    final configPath = e2ePackageConfigPath;
    if (File(configPath).existsSync()) {
      return configPath;
    }
    return null;
  }

  /// Writes [dartSource] (and any [extraFiles]) into a unique temporary
  /// directory under [Directory.systemTemp], executes it with the active Dart
  /// SDK using the resolved `package_config.json`, and cleans up the temporary
  /// directory in a `finally` block.
  ///
  /// When [enableAsserts] is `true` (the default), passes `--enable-asserts`
  /// to `dart run` so `assert(...)` checks in generated-scanner harnesses are
  /// enforced while [scriptArgs] still forward verbatim to the target script.
  static Future<E2eProcessResult> runDartScript(
    String dartSource, {
    String fileName = 'harness.dart',
    Map<String, String>? extraFiles,
    List<String> scriptArgs = const [],
    bool enableAsserts = true,
  }) async {
    final tempDir = await Directory.systemTemp.createTemp(
      're2dart_e2e_script_',
    );
    try {
      await _writeRelativeFile(tempDir.path, fileName, dartSource);
      if (extraFiles != null) {
        for (final entry in extraFiles.entries) {
          await _writeRelativeFile(tempDir.path, entry.key, entry.value);
        }
      }
      final pkgConfig = _resolvePackageConfigPath();
      final scriptPath = p.join(tempDir.path, fileName);
      final processArgs = <String>[
        if (pkgConfig != null) '--packages=$pkgConfig',
        'run',
        if (enableAsserts) '--enable-asserts',
        scriptPath,
        ...scriptArgs,
      ];
      return await _runDart(processArgs, workingDirectory: tempDir.path);
    } finally {
      await tempDir.delete(recursive: true);
    }
  }

  /// Invokes the `re2dart` CLI with [args] in [workingDirectory] (defaults to
  /// [re2dartPackageDir]).
  ///
  /// Uses `dart run re2dart ...` when the working directory resolves `re2dart`
  /// directly; otherwise invokes `bin/re2dart.dart` with `--packages=...` so
  /// arbitrary external working directories work cleanly.
  static Future<E2eProcessResult> runRe2dartCli(
    List<String> args, {
    String? workingDirectory,
  }) async {
    final cwd = workingDirectory ?? re2dartPackageDir;
    if (_canRunRe2dartByPackageName(cwd)) {
      return _runDart(<String>[
        'run',
        're2dart',
        ...args,
      ], workingDirectory: cwd);
    }
    final pkgConfig = _resolvePackageConfigPath();
    final cliScript = p.join(re2dartPackageDir, 'bin', 're2dart.dart');
    return _runDart(
      <String>[
        if (pkgConfig != null) '--packages=$pkgConfig',
        cliScript,
        ...args,
      ],
      workingDirectory: cwd,
    );
  }

  static bool _canRunRe2dartByPackageName(String cwd) {
    final canonicalCwd = p.canonicalize(cwd);
    final canonicalRe2dart = p.canonicalize(re2dartPackageDir);
    final canonicalE2e = p.canonicalize(e2ePackageDir);
    if (p.equals(canonicalCwd, canonicalRe2dart) ||
        p.isWithin(canonicalRe2dart, canonicalCwd) ||
        p.equals(canonicalCwd, canonicalE2e) ||
        p.isWithin(canonicalE2e, canonicalCwd)) {
      return true;
    }
    var dir = canonicalCwd;
    while (true) {
      if (File(p.join(dir, 'pubspec.yaml')).existsSync()) {
        final cfg = File(p.join(dir, '.dart_tool', 'package_config.json'));
        if (!cfg.existsSync()) return false;
        try {
          final parsed = jsonDecode(cfg.readAsStringSync());
          if (parsed is Map<String, Object?>) {
            final packages = parsed['packages'];
            if (packages is List<Object?>) {
              return packages.any(
                (pkg) =>
                    pkg is Map<String, Object?> && pkg['name'] == 're2dart',
              );
            }
          }
        } on Object {
          return false;
        }
        return false;
      }
      final parent = p.dirname(dir);
      if (parent == dir) return false;
      dir = parent;
    }
  }

  /// Runs `dart run tool/generate_unicode_tables.dart --check` inside
  /// [re2dartPackageDir].
  static Future<E2eProcessResult> runUnicodeGeneratorCheck() => _runDart(
    const <String>['run', 'tool/generate_unicode_tables.dart', '--check'],
    workingDirectory: re2dartPackageDir,
  );

  /// Creates an isolated temporary Dart package named [tempPackageName]
  /// (`re2dart_e2e_temp`) depending on `re2dart` (unless [files] overrides
  /// `pubspec.yaml`), runs `dart pub get` (offline first with online fallback)
  /// and `dart run build_runner build` (defaulting to `--force-jit`),
  /// optionally runs [runScriptRelativePath] with `--enable-asserts`, captures
  /// generated `*.g.dart` files, and deletes the temporary directory in
  /// `finally`.
  static Future<E2eProcessResult> runTempBuildRunnerProject({
    required Map<String, String> files,
    String? buildYamlContent,
    List<String> extraBuildArgs = const [],
    String? runScriptRelativePath,
  }) async {
    final result = await _runTempBuildProject(
      files: files,
      buildYamlContent: buildYamlContent,
      extraBuildArgs: extraBuildArgs,
      runScriptRelativePath: runScriptRelativePath,
    );
    if (!result.pubGetResult.succeeded) {
      return result.pubGetResult;
    }
    if (runScriptRelativePath != null && result.runResult != null) {
      final runRes = result.runResult!;
      return E2eProcessResult(
        exitCode: runRes.exitCode,
        stdout: runRes.stdout,
        stderr: runRes.stderr,
        generatedFiles: result.generatedFiles,
      );
    }
    return E2eProcessResult(
      exitCode: result.buildResult.exitCode,
      stdout: result.buildResult.stdout,
      stderr: result.buildResult.stderr,
      generatedFiles: result.generatedFiles,
    );
  }

  /// Builds an isolated temporary Dart package named [tempPackageName]
  /// (`re2dart_e2e_temp`) with `build_runner`, captures all generated
  /// `*.g.dart` outputs, writes [entryMainDart] to `bin/main.dart` (so it can
  /// import [libFiles] via `package:re2dart_e2e_temp/...`), executes it with
  /// `--enable-asserts` if the build succeeded, and cleans up the temporary
  /// directory in `finally`.
  static Future<E2eTempPackageResult> runTempBuildAndExecute({
    required Map<String, String> libFiles,
    required String entryMainDart,
    String? buildYamlContent,
    List<String> extraBuildArgs = const [],
  }) {
    final allFiles = <String, String>{};
    for (final entry in libFiles.entries) {
      final normalizedKey = _normalizeTempLibPath(entry.key);
      allFiles[normalizedKey] = entry.value;
    }
    allFiles['bin/main.dart'] = entryMainDart;
    return _runTempBuildProject(
      files: allFiles,
      buildYamlContent: buildYamlContent,
      extraBuildArgs: extraBuildArgs,
      runScriptRelativePath: 'bin/main.dart',
    );
  }

  static String _normalizeTempLibPath(String rawPath) {
    final posixPath = rawPath.replaceAll('\\', '/');
    if (posixPath.startsWith('lib/') ||
        posixPath.startsWith('bin/') ||
        posixPath.startsWith('test/') ||
        posixPath == 'pubspec.yaml' ||
        posixPath == 'build.yaml' ||
        posixPath == 'analysis_options.yaml') {
      return posixPath;
    }
    return 'lib/$posixPath';
  }

  static Future<E2eTempPackageResult> _runTempBuildProject({
    required Map<String, String> files,
    String? buildYamlContent,
    List<String> extraBuildArgs = const [],
    String? runScriptRelativePath,
  }) async {
    final tempDir = await Directory.systemTemp.createTemp('re2dart_e2e_build_');
    try {
      if (!files.containsKey('pubspec.yaml')) {
        final pubspec =
            '''
name: $tempPackageName
publish_to: none

environment:
  sdk: ^3.11.0

dependencies:
  re2dart:
    path: ${jsonEncode(re2dartPackageDir)}
  source_span: ^1.10.2

dev_dependencies:
  build_runner: ^2.15.0
''';
        await _writeRelativeFile(tempDir.path, 'pubspec.yaml', pubspec);
      }

      for (final entry in files.entries) {
        await _writeRelativeFile(tempDir.path, entry.key, entry.value);
      }

      if (buildYamlContent != null) {
        await _writeRelativeFile(tempDir.path, 'build.yaml', buildYamlContent);
      }

      var pubGetResult = await _runDart(
        const <String>['pub', 'get', '--offline'],
        workingDirectory: tempDir.path,
      );
      if (!pubGetResult.succeeded) {
        pubGetResult = await _runDart(
          const <String>['pub', 'get'],
          workingDirectory: tempDir.path,
        );
      }
      if (!pubGetResult.succeeded) {
        return E2eTempPackageResult(
          pubGetResult: pubGetResult,
          buildResult: const E2eProcessResult(
            exitCode: -1,
            stdout: '',
            stderr: 'Skipped build_runner because dart pub get failed.',
          ),
          generatedFiles: const {},
        );
      }

      final hasForceFlag = extraBuildArgs.any(
        (arg) => arg == '--force-aot' || arg == '--force-jit',
      );
      final buildArgs = <String>[
        'run',
        'build_runner',
        'build',
        if (!hasForceFlag) '--force-jit',
        ...extraBuildArgs,
      ];
      final buildResult = await _runDart(
        buildArgs,
        workingDirectory: tempDir.path,
      );

      final generated = await _collectGeneratedFiles(tempDir);

      E2eProcessResult? runResult;
      if (buildResult.succeeded && runScriptRelativePath != null) {
        runResult = await _runDart(
          <String>['run', '--enable-asserts', runScriptRelativePath],
          workingDirectory: tempDir.path,
        );
      }

      return E2eTempPackageResult(
        pubGetResult: pubGetResult,
        buildResult: buildResult,
        generatedFiles: Map<String, String>.unmodifiable(generated),
        runResult: runResult,
      );
    } finally {
      await tempDir.delete(recursive: true);
    }
  }

  static Future<Map<String, String>> _collectGeneratedFiles(
    Directory rootDir,
  ) async {
    final generated = <String, String>{};
    await for (final entity in rootDir.list(
      recursive: true,
      followLinks: false,
    )) {
      if (entity is! File) continue;
      final relParts = p.split(p.relative(entity.path, from: rootDir.path));
      if (relParts.isNotEmpty && relParts.first == '.dart_tool') continue;
      if (!entity.path.endsWith('.g.dart')) continue;
      final posixKey = p.posix.joinAll(relParts);
      generated[posixKey] = await entity.readAsString();
    }
    return generated;
  }

  static Future<void> _writeRelativeFile(
    String rootPath,
    String relativePath,
    String content,
  ) async {
    final fullPath = p.join(rootPath, relativePath);
    final parent = Directory(p.dirname(fullPath));
    if (!parent.existsSync()) {
      await parent.create(recursive: true);
    }
    await File(fullPath).writeAsString(content);
  }

  static Future<E2eProcessResult> _runDart(
    List<String> args, {
    required String workingDirectory,
  }) async {
    final result = await Process.run(
      Platform.resolvedExecutable,
      args,
      workingDirectory: workingDirectory,
      stdoutEncoding: utf8,
      stderrEncoding: utf8,
    );
    return E2eProcessResult(
      exitCode: result.exitCode,
      stdout: result.stdout as String,
      stderr: result.stderr as String,
    );
  }
}
