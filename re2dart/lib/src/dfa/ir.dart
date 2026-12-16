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

/// Half-open UTF-16 code-unit interval `[start, end)` mapped to [classId].
@immutable
final class IrAlphabetRange {
  const IrAlphabetRange({
    required this.start,
    required this.end,
    required this.classId,
  });

  factory IrAlphabetRange.fromJson(Map<String, Object?> json) =>
      IrAlphabetRange(
        start: _readInt(json, 'start'),
        end: _readInt(json, 'end'),
        classId: _readInt(json, 'classId'),
      );

  /// Inclusive UTF-16 start code unit (`0..65535`).
  final int start;

  /// Exclusive UTF-16 end code unit (`1..65536`).
  final int end;

  /// Equivalence class ID (`1..classCount-1`).
  final int classId;

  Map<String, Object?> toJson() => <String, Object?>{
    'start': start,
    'end': end,
    'classId': classId,
  };

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is IrAlphabetRange &&
          start == other.start &&
          end == other.end &&
          classId == other.classId;

  @override
  int get hashCode => Object.hash(start, end, classId);

  @override
  String toString() => 'IrAlphabetRange([$start, $end) -> $classId)';
}

/// Partition of `[0, 65536)` into equivalence classes `1..classCount-1`,
/// with [eofClass] reserved at `0`.
@immutable
final class IrAlphabet {
  IrAlphabet({
    required this.classCount,
    this.eofClass = 0,
    required List<IrAlphabetRange> ranges,
  }) : ranges = List<IrAlphabetRange>.unmodifiable(ranges);

  factory IrAlphabet.fromJson(Map<String, Object?> json) => IrAlphabet(
    classCount: _readInt(json, 'classCount'),
    eofClass: _readInt(json, 'eofClass'),
    ranges: [
      for (final r in _readList(json, 'ranges'))
        IrAlphabetRange.fromJson(_expectMap(r, 'alphabet.ranges[]')),
    ],
  );

  /// Total number of equivalence classes including [eofClass] (`>= 2`).
  final int classCount;

  /// Reserved EOF class ID (always `0`).
  final int eofClass;

  /// Contiguous sorted ranges partitioning `[0, 65536)`.
  final List<IrAlphabetRange> ranges;

  /// Returns the equivalence class ID for UTF-16 [codeUnit] (`0..0xFFFF`).
  int classify(int codeUnit) {
    RangeError.checkValueInInterval(codeUnit, 0, 0xFFFF, 'codeUnit');
    var lo = 0;
    var hi = ranges.length - 1;
    while (lo <= hi) {
      final mid = (lo + hi) >>> 1;
      final r = ranges[mid];
      if (codeUnit < r.start) {
        hi = mid - 1;
      } else if (codeUnit >= r.end) {
        lo = mid + 1;
      } else {
        return r.classId;
      }
    }
    throw StateError(
      'IrAlphabet does not cover code unit 0x${codeUnit.toRadixString(16)}',
    );
  }

  Map<String, Object?> toJson() => <String, Object?>{
    'classCount': classCount,
    'eofClass': eofClass,
    'ranges': [for (final r in ranges) r.toJson()],
  };

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is IrAlphabet &&
          classCount == other.classCount &&
          eofClass == other.eofClass &&
          _listEquals(ranges, other.ranges);

  @override
  int get hashCode => Object.hash(classCount, eofClass, Object.hashAll(ranges));

  @override
  String toString() =>
      'IrAlphabet(classCount: $classCount, eofClass: $eofClass, '
      'ranges: ${ranges.length})';
}

/// Capture group register mapping within an [IrRule].
@immutable
final class IrCapture {
  const IrCapture({
    required this.group,
    required this.name,
    required this.startReg,
    required this.endReg,
  });

  factory IrCapture.fromJson(Map<String, Object?> json) => IrCapture(
    group: _readInt(json, 'group'),
    name: _readNullableString(json, 'name'),
    startReg: _readInt(json, 'startReg'),
    endReg: _readInt(json, 'endReg'),
  );

  /// 1-based capture group index.
  final int group;

  /// Optional capture group name (`null` for unnamed captures).
  final String? name;

  /// Register index holding capture start UTF-16 offset (`-1` if unmatched).
  final int startReg;

  /// Register index holding capture end UTF-16 offset (`-1` if unmatched).
  final int endReg;

  Map<String, Object?> toJson() => <String, Object?>{
    'group': group,
    'name': name,
    'startReg': startReg,
    'endReg': endReg,
  };

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is IrCapture &&
          group == other.group &&
          name == other.name &&
          startReg == other.startReg &&
          endReg == other.endReg;

  @override
  int get hashCode => Object.hash(group, name, startReg, endReg);

  @override
  String toString() =>
      'IrCapture(group: $group, name: $name, '
      'startReg: $startReg, endReg: $endReg)';
}

/// Rule metadata entry in [ScannerIr.rules].
@immutable
final class IrRule {
  IrRule({
    required this.id,
    required this.name,
    this.matchEndReg,
    List<IrCapture> captures = const <IrCapture>[],
  }) : captures = List<IrCapture>.unmodifiable(captures);

  factory IrRule.fromJson(Map<String, Object?> json) => IrRule(
    id: _readInt(json, 'id'),
    name: _readString(json, 'name'),
    matchEndReg: _readNullableInt(json, 'matchEndReg'),
    captures: [
      for (final c in _readList(json, 'captures'))
        IrCapture.fromJson(_expectMap(c, 'rules[].captures[]')),
    ],
  );

  /// 0-based rule index matching its position in [ScannerIr.rules].
  final int id;

  /// Rule identifier (e.g. action method name or `RuleSpec.name`).
  final String name;

  /// Optional register holding `@matchEnd` for trailing lookahead `r1(?=r2)`.
  final int? matchEndReg;

  /// Capturing groups defined on this rule.
  final List<IrCapture> captures;

  Map<String, Object?> toJson() => <String, Object?>{
    'id': id,
    'name': name,
    'matchEndReg': matchEndReg,
    'captures': [for (final c in captures) c.toJson()],
  };

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is IrRule &&
          id == other.id &&
          name == other.name &&
          matchEndReg == other.matchEndReg &&
          _listEquals(captures, other.captures);

  @override
  int get hashCode =>
      Object.hash(id, name, matchEndReg, Object.hashAll(captures));

  @override
  String toString() =>
      'IrRule(id: $id, name: $name, matchEndReg: $matchEndReg, '
      'captures: $captures)';
}

/// Entry state IDs for the mutually exclusive 1-unit lookbehind contexts.
@immutable
final class IrStartStates {
  const IrStartStates({
    required this.startOfInput,
    required this.afterLineTerminator,
    required this.afterWord,
    int? afterUnicodeIgnoreCaseWord,
    required this.afterLeadSurrogate,
    required this.afterNonWord,
  }) : afterUnicodeIgnoreCaseWord = afterUnicodeIgnoreCaseWord ?? afterWord;

  /// Convenience constructor when all lookbehind contexts share [stateId].
  const IrStartStates.uniform(int stateId)
    : startOfInput = stateId,
      afterLineTerminator = stateId,
      afterWord = stateId,
      afterUnicodeIgnoreCaseWord = stateId,
      afterLeadSurrogate = stateId,
      afterNonWord = stateId;

  factory IrStartStates.fromJson(Map<String, Object?> json) {
    final afterWord = _readInt(json, 'afterWord');
    return IrStartStates(
      startOfInput: _readInt(json, 'startOfInput'),
      afterLineTerminator: _readInt(json, 'afterLineTerminator'),
      afterWord: afterWord,
      afterUnicodeIgnoreCaseWord:
          _readNullableInt(json, 'afterUnicodeIgnoreCaseWord') ?? afterWord,
      afterLeadSurrogate: _readInt(json, 'afterLeadSurrogate'),
      afterNonWord: _readInt(json, 'afterNonWord'),
    );
  }

  final int startOfInput;
  final int afterLineTerminator;
  final int afterWord;
  final int afterUnicodeIgnoreCaseWord;
  final int afterLeadSurrogate;
  final int afterNonWord;

  /// All start state IDs in canonical order (`afterUnicodeIgnoreCaseWord`
  /// included when distinct from [afterWord]).
  List<int> get values => <int>[
    startOfInput,
    afterLineTerminator,
    afterWord,
    if (afterUnicodeIgnoreCaseWord != afterWord) afterUnicodeIgnoreCaseWord,
    afterLeadSurrogate,
    afterNonWord,
  ];

  Map<String, Object?> toJson() => <String, Object?>{
    'startOfInput': startOfInput,
    'afterLineTerminator': afterLineTerminator,
    'afterWord': afterWord,
    if (afterUnicodeIgnoreCaseWord != afterWord)
      'afterUnicodeIgnoreCaseWord': afterUnicodeIgnoreCaseWord,
    'afterLeadSurrogate': afterLeadSurrogate,
    'afterNonWord': afterNonWord,
  };

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is IrStartStates &&
          startOfInput == other.startOfInput &&
          afterLineTerminator == other.afterLineTerminator &&
          afterWord == other.afterWord &&
          afterUnicodeIgnoreCaseWord == other.afterUnicodeIgnoreCaseWord &&
          afterLeadSurrogate == other.afterLeadSurrogate &&
          afterNonWord == other.afterNonWord;

  @override
  int get hashCode => Object.hash(
    startOfInput,
    afterLineTerminator,
    afterWord,
    afterUnicodeIgnoreCaseWord,
    afterLeadSurrogate,
    afterNonWord,
  );

  @override
  String toString() =>
      'IrStartStates(startOfInput: $startOfInput, '
      'afterLineTerminator: $afterLineTerminator, '
      'afterWord: $afterWord, '
      '${afterUnicodeIgnoreCaseWord != afterWord ? "afterUnicodeIgnoreCaseWord: $afterUnicodeIgnoreCaseWord, " : ""}'
      'afterLeadSurrogate: $afterLeadSurrogate, '
      'afterNonWord: $afterNonWord)';
}

/// Kind of tag register operation in [ScannerIr.tagCommands].
enum IrTagOpKind { setPos, setNeg, copy }

/// Single sequential tag-register instruction.
@immutable
final class IrTagOp {
  /// Sets `regs[dst] = pos`.
  const IrTagOp.setPos(this.dst) : op = IrTagOpKind.setPos, src = null;

  /// Sets `regs[dst] = -1` (unmatched capture).
  const IrTagOp.setNeg(this.dst) : op = IrTagOpKind.setNeg, src = null;

  /// Sets `regs[dst] = regs[src]`.
  const IrTagOp.copy({required this.dst, required int this.src})
    : op = IrTagOpKind.copy;

  factory IrTagOp.fromJson(Map<String, Object?> json) {
    final opName = _readString(json, 'op');
    final dst = _readInt(json, 'dst');
    switch (opName) {
      case 'setPos':
        if (json.containsKey('src') && json['src'] != null) {
          throw const FormatException('setPos tag op must not specify "src"');
        }
        return IrTagOp.setPos(dst);
      case 'setNeg':
        if (json.containsKey('src') && json['src'] != null) {
          throw const FormatException('setNeg tag op must not specify "src"');
        }
        return IrTagOp.setNeg(dst);
      case 'copy':
        return IrTagOp.copy(dst: dst, src: _readInt(json, 'src'));
      default:
        throw FormatException('Unknown IrTagOp kind "$opName"');
    }
  }

  /// Operation kind.
  final IrTagOpKind op;

  /// Destination register index (`0..registerCount-1`).
  final int dst;

  /// Source register index (non-null iff [op] is [IrTagOpKind.copy]).
  final int? src;

  Map<String, Object?> toJson() => switch (op) {
    IrTagOpKind.setPos => <String, Object?>{'op': 'setPos', 'dst': dst},
    IrTagOpKind.setNeg => <String, Object?>{'op': 'setNeg', 'dst': dst},
    IrTagOpKind.copy => <String, Object?>{
      'op': 'copy',
      'dst': dst,
      'src': src,
    },
  };

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is IrTagOp &&
          op == other.op &&
          dst == other.dst &&
          src == other.src;

  @override
  int get hashCode => Object.hash(op, dst, src);

  @override
  String toString() => switch (op) {
    IrTagOpKind.setPos => 'IrTagOp.setPos($dst)',
    IrTagOpKind.setNeg => 'IrTagOp.setNeg($dst)',
    IrTagOpKind.copy => 'IrTagOp.copy(dst: $dst, src: $src)',
  };
}

/// Outgoing transition from an [IrState] on equivalence class [classId].
@immutable
final class IrTransition {
  const IrTransition({
    required this.classId,
    required this.to,
    this.tagCmd = 0,
    this.lookaheadAcceptRule,
    this.lookaheadTagCmd = 0,
  });

  factory IrTransition.fromJson(Map<String, Object?> json) => IrTransition(
    classId: _readInt(json, 'classId'),
    to: _readNullableInt(json, 'to'),
    tagCmd: _readInt(json, 'tagCmd'),
    lookaheadAcceptRule: _readNullableInt(json, 'lookaheadAcceptRule'),
    lookaheadTagCmd: _readInt(json, 'lookaheadTagCmd'),
  );

  /// Input equivalence class ID (`1..alphabet.classCount-1`).
  final int classId;

  /// Target state ID, or `null` for a dead lookahead-only arc.
  final int? to;

  /// Consuming tag-command pool index executed at `pos` before advancing.
  final int tagCmd;

  /// Optional pre-step zero-width lookahead accept rule ID (executed BEFORE
  /// [tagCmd] and before advancing `pos`).
  final int? lookaheadAcceptRule;

  /// Tag-command pool index executed on [lookaheadAcceptRule] acceptance.
  final int lookaheadTagCmd;

  Map<String, Object?> toJson() => <String, Object?>{
    'classId': classId,
    'to': to,
    'tagCmd': tagCmd,
    'lookaheadAcceptRule': lookaheadAcceptRule,
    'lookaheadTagCmd': lookaheadTagCmd,
  };

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is IrTransition &&
          classId == other.classId &&
          to == other.to &&
          tagCmd == other.tagCmd &&
          lookaheadAcceptRule == other.lookaheadAcceptRule &&
          lookaheadTagCmd == other.lookaheadTagCmd;

  @override
  int get hashCode =>
      Object.hash(classId, to, tagCmd, lookaheadAcceptRule, lookaheadTagCmd);

  @override
  String toString() =>
      'IrTransition(classId: $classId, to: $to, tagCmd: $tagCmd, '
      'lookaheadAcceptRule: $lookaheadAcceptRule, '
      'lookaheadTagCmd: $lookaheadTagCmd)';
}

/// Single state in a canonical [ScannerIr] LA-TDFA.
@immutable
final class IrState {
  IrState({
    required this.id,
    this.acceptRule,
    this.finalTagCmd = 0,
    this.eofAcceptRule,
    this.eofTagCmd = 0,
    this.saveMarker = false,
    List<IrTransition> transitions = const <IrTransition>[],
  }) : transitions = List<IrTransition>.unmodifiable(transitions),
       _transitionByClass = Map<int, IrTransition>.unmodifiable(
         <int, IrTransition>{for (final t in transitions) t.classId: t},
       );

  factory IrState.fromJson(Map<String, Object?> json) => IrState(
    id: _readInt(json, 'id'),
    acceptRule: _readNullableInt(json, 'acceptRule'),
    finalTagCmd: _readInt(json, 'finalTagCmd'),
    eofAcceptRule: _readNullableInt(json, 'eofAcceptRule'),
    eofTagCmd: _readInt(json, 'eofTagCmd'),
    saveMarker: _readBool(json, 'saveMarker'),
    transitions: [
      for (final t in _readList(json, 'transitions'))
        IrTransition.fromJson(_expectMap(t, 'states[].transitions[]')),
    ],
  );

  /// 0-based state ID matching its index in [ScannerIr.states].
  final int id;

  /// Unconditional state-level accept rule ID, or `null`.
  final int? acceptRule;

  /// Tag-command pool index executed on [acceptRule] acceptance.
  final int finalTagCmd;

  /// EOF accept rule ID when `pos == end`, or `null`.
  final int? eofAcceptRule;

  /// Tag-command pool index executed on [eofAcceptRule] acceptance.
  final int eofTagCmd;

  /// Whether entering this state snapshots acceptance + marker immediately.
  final bool saveMarker;

  /// Outgoing transitions (at most one per equivalence class).
  final List<IrTransition> transitions;

  final Map<int, IrTransition> _transitionByClass;

  /// O(1) lookup of the outgoing transition for [classId], or `null` if dead.
  IrTransition? transitionFor(int classId) => _transitionByClass[classId];

  Map<String, Object?> toJson() => <String, Object?>{
    'id': id,
    'acceptRule': acceptRule,
    'finalTagCmd': finalTagCmd,
    'eofAcceptRule': eofAcceptRule,
    'eofTagCmd': eofTagCmd,
    'saveMarker': saveMarker,
    'transitions': [for (final t in transitions) t.toJson()],
  };

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is IrState &&
          id == other.id &&
          acceptRule == other.acceptRule &&
          finalTagCmd == other.finalTagCmd &&
          eofAcceptRule == other.eofAcceptRule &&
          eofTagCmd == other.eofTagCmd &&
          saveMarker == other.saveMarker &&
          _listEquals(transitions, other.transitions);

  @override
  int get hashCode => Object.hash(
    id,
    acceptRule,
    finalTagCmd,
    eofAcceptRule,
    eofTagCmd,
    saveMarker,
    Object.hashAll(transitions),
  );

  @override
  String toString() =>
      'IrState(id: $id, acceptRule: $acceptRule, finalTagCmd: $finalTagCmd, '
      'eofAcceptRule: $eofAcceptRule, eofTagCmd: $eofTagCmd, '
      'saveMarker: $saveMarker, transitions: ${transitions.length})';
}

/// Canonical Lookahead Tagged DFA interchange representation (`re2dart-ir` v1).
@immutable
final class ScannerIr {
  ScannerIr({
    this.format = currentFormat,
    this.version = currentVersion,
    required this.unicode,
    this.unicodeIgnoreCaseWordBoundary = false,
    required this.matchPolicy,
    required this.alphabet,
    required this.registerCount,
    required this.needsMarker,
    required List<IrRule> rules,
    required this.startStates,
    required List<List<IrTagOp>> tagCommands,
    required List<IrState> states,
  }) : rules = List<IrRule>.unmodifiable(rules),
       tagCommands = List<List<IrTagOp>>.unmodifiable([
         for (final cmd in tagCommands) List<IrTagOp>.unmodifiable(cmd),
       ]),
       states = List<IrState>.unmodifiable(states);

  /// Deserializes and validates a `re2dart-ir` v1 JSON object.
  ///
  /// Throws [FormatException] if the JSON structure or any IR invariant fails.
  factory ScannerIr.fromJson(Map<String, Object?> json) {
    final unicodeIgnoreCaseWordBoundary =
        _readOptionalBool(json, 'unicodeIgnoreCaseWordBoundary') ?? false;
    final ir = ScannerIr(
      format: _readString(json, 'format'),
      version: _readInt(json, 'version'),
      unicode: _readBool(json, 'unicode'),
      unicodeIgnoreCaseWordBoundary: unicodeIgnoreCaseWordBoundary,
      matchPolicy: _parseMatchPolicy(_readString(json, 'matchPolicy')),
      alphabet: IrAlphabet.fromJson(_readMap(json, 'alphabet')),
      registerCount: _readInt(json, 'registerCount'),
      needsMarker: _readBool(json, 'needsMarker'),
      rules: [
        for (final r in _readList(json, 'rules'))
          IrRule.fromJson(_expectMap(r, 'rules[]')),
      ],
      startStates: IrStartStates.fromJson(_readMap(json, 'startStates')),
      tagCommands: [
        for (final cmd in _readList(json, 'tagCommands'))
          [
            for (final op in _expectList(cmd, 'tagCommands[]'))
              IrTagOp.fromJson(_expectMap(op, 'tagCommands[][]')),
          ],
      ],
      states: [
        for (final s in _readList(json, 'states'))
          IrState.fromJson(_expectMap(s, 'states[]')),
      ],
    );
    ir.validate();
    return ir;
  }

  /// Expected value of [format] in schema v1.
  static const String currentFormat = 're2dart-ir';

  /// Expected value of [version] in schema v1.
  static const int currentVersion = 1;

  final String format;
  final int version;
  final bool unicode;

  /// Whether `StartContext.afterWord` treats `U+017F` (`ſ`) and `U+212A` (`K`)
  /// as word characters (required when `unicode: true` and `caseSensitive: false`
  /// with `\b`/`\B`).
  ///
  /// Omitted from [toJson] when `false` to preserve exact `re2dart-ir` v1
  /// wire output; optional in [ScannerIr.fromJson] defaulting to `false`.
  final bool unicodeIgnoreCaseWordBoundary;

  final MatchPolicy matchPolicy;
  final IrAlphabet alphabet;
  final int registerCount;
  final bool needsMarker;
  final List<IrRule> rules;
  final IrStartStates startStates;
  final List<List<IrTagOp>> tagCommands;
  final List<IrState> states;

  /// Validates all canonical `re2dart-ir` v1 schema invariants.
  ///
  /// Throws [FormatException] describing the first violated invariant.
  void validate() {
    if (format != currentFormat) {
      throw FormatException(
        'Invalid format "$format": expected "$currentFormat"',
      );
    }
    if (version != currentVersion) {
      throw FormatException(
        'Unsupported version $version: expected $currentVersion',
      );
    }
    if (!unicode && unicodeIgnoreCaseWordBoundary) {
      throw const FormatException(
        'unicodeIgnoreCaseWordBoundary cannot be true when unicode is false',
      );
    }

    // Alphabet invariants.
    if (alphabet.eofClass != 0) {
      throw FormatException(
        'alphabet.eofClass must be 0, got ${alphabet.eofClass}',
      );
    }
    if (alphabet.classCount < 2) {
      throw FormatException(
        'alphabet.classCount must be >= 2, got ${alphabet.classCount}',
      );
    }
    if (alphabet.ranges.isEmpty) {
      throw const FormatException('alphabet.ranges must not be empty');
    }
    if (alphabet.ranges.first.start != 0) {
      throw FormatException(
        'alphabet.ranges must start at 0, got ${alphabet.ranges.first.start}',
      );
    }
    if (alphabet.ranges.last.end != 0x10000) {
      throw FormatException(
        'alphabet.ranges must end at 65536, got ${alphabet.ranges.last.end}',
      );
    }
    final seenClasses = <int>{alphabet.eofClass};
    for (var i = 0; i < alphabet.ranges.length; i++) {
      final r = alphabet.ranges[i];
      if (r.start < 0 || r.start >= r.end || r.end > 0x10000) {
        throw FormatException(
          'Invalid alphabet range at index $i: [${r.start}, ${r.end})',
        );
      }
      if (i > 0 && alphabet.ranges[i - 1].end != r.start) {
        throw FormatException(
          'Non-contiguous alphabet ranges at index $i: '
          'prev.end=${alphabet.ranges[i - 1].end}, start=${r.start}',
        );
      }
      if (r.classId < 1 || r.classId >= alphabet.classCount) {
        throw FormatException(
          'alphabet range classId ${r.classId} out of bounds '
          '1..${alphabet.classCount - 1}',
        );
      }
      seenClasses.add(r.classId);
    }
    if (seenClasses.length != alphabet.classCount) {
      throw FormatException(
        'alphabet class IDs have gaps: expected ${alphabet.classCount} '
        'distinct classes, found ${seenClasses.length}',
      );
    }

    // Register invariants.
    if (registerCount < 0) {
      throw FormatException(
        'registerCount must be >= 0, got $registerCount',
      );
    }

    // Rule invariants.
    for (var i = 0; i < rules.length; i++) {
      final rule = rules[i];
      if (rule.id != i) {
        throw FormatException('rules[$i].id is ${rule.id}, expected $i');
      }
      final me = rule.matchEndReg;
      if (me != null && (me < 0 || me >= registerCount)) {
        throw FormatException(
          'rules[$i].matchEndReg ($me) out of bounds 0..${registerCount - 1}',
        );
      }
      final seenGroups = <int>{};
      final seenNames = <String>{};
      for (final c in rule.captures) {
        if (c.group < 1) {
          throw FormatException(
            'rules[$i] capture group must be >= 1, got ${c.group}',
          );
        }
        if (!seenGroups.add(c.group)) {
          throw FormatException(
            'rules[$i] has duplicate capture group ${c.group}',
          );
        }
        if (c.name != null) {
          if (c.name!.isEmpty) {
            throw FormatException('rules[$i] capture name must not be empty');
          }
          if (!seenNames.add(c.name!)) {
            throw FormatException(
              'rules[$i] has duplicate capture name "${c.name}"',
            );
          }
        }
        if (c.startReg < 0 || c.startReg >= registerCount) {
          throw FormatException(
            'rules[$i] capture ${c.group} startReg (${c.startReg}) '
            'out of bounds 0..${registerCount - 1}',
          );
        }
        if (c.endReg < 0 || c.endReg >= registerCount) {
          throw FormatException(
            'rules[$i] capture ${c.group} endReg (${c.endReg}) '
            'out of bounds 0..${registerCount - 1}',
          );
        }
      }
    }

    // Tag command invariants.
    if (tagCommands.isEmpty || tagCommands[0].isNotEmpty) {
      throw const FormatException(
        'tagCommands must be non-empty and tagCommands[0] must be []',
      );
    }
    for (var i = 0; i < tagCommands.length; i++) {
      for (final op in tagCommands[i]) {
        if (op.dst < 0 || op.dst >= registerCount) {
          throw FormatException(
            'tagCommands[$i] dst (${op.dst}) out of bounds '
            '0..${registerCount - 1}',
          );
        }
        if (op.op == IrTagOpKind.copy) {
          final src = op.src;
          if (src == null || src < 0 || src >= registerCount) {
            throw FormatException(
              'tagCommands[$i] copy src ($src) out of bounds '
              '0..${registerCount - 1}',
            );
          }
        } else if (op.src != null) {
          throw FormatException(
            'tagCommands[$i] ${op.op.name} op must have null src',
          );
        }
      }
    }

    // State & start-state invariants.
    if (states.isEmpty) {
      throw const FormatException('states must not be empty');
    }
    for (final entry in <String, int>{
      'startOfInput': startStates.startOfInput,
      'afterLineTerminator': startStates.afterLineTerminator,
      'afterWord': startStates.afterWord,
      'afterUnicodeIgnoreCaseWord': startStates.afterUnicodeIgnoreCaseWord,
      'afterLeadSurrogate': startStates.afterLeadSurrogate,
      'afterNonWord': startStates.afterNonWord,
    }.entries) {
      if (entry.value < 0 || entry.value >= states.length) {
        throw FormatException(
          'startStates.${entry.key} (${entry.value}) out of bounds '
          '0..${states.length - 1}',
        );
      }
    }

    for (var i = 0; i < states.length; i++) {
      final s = states[i];
      if (s.id != i) {
        throw FormatException('states[$i].id is ${s.id}, expected $i');
      }
      if (s.acceptRule != null &&
          (s.acceptRule! < 0 || s.acceptRule! >= rules.length)) {
        throw FormatException(
          'states[$i].acceptRule (${s.acceptRule}) out of bounds',
        );
      }
      if (s.finalTagCmd < 0 || s.finalTagCmd >= tagCommands.length) {
        throw FormatException(
          'states[$i].finalTagCmd (${s.finalTagCmd}) out of bounds',
        );
      }
      if (s.acceptRule == null && s.finalTagCmd != 0) {
        throw FormatException(
          'states[$i].finalTagCmd must be 0 when acceptRule is null',
        );
      }
      if (s.eofAcceptRule != null &&
          (s.eofAcceptRule! < 0 || s.eofAcceptRule! >= rules.length)) {
        throw FormatException(
          'states[$i].eofAcceptRule (${s.eofAcceptRule}) out of bounds',
        );
      }
      if (s.eofTagCmd < 0 || s.eofTagCmd >= tagCommands.length) {
        throw FormatException(
          'states[$i].eofTagCmd (${s.eofTagCmd}) out of bounds',
        );
      }
      if (s.eofAcceptRule == null && s.eofTagCmd != 0) {
        throw FormatException(
          'states[$i].eofTagCmd must be 0 when eofAcceptRule is null',
        );
      }
      if (s.saveMarker) {
        if (s.acceptRule == null) {
          throw FormatException(
            'states[$i].saveMarker cannot be true when acceptRule is null',
          );
        }
        if (!needsMarker) {
          throw FormatException(
            'states[$i].saveMarker is true, so needsMarker must be true',
          );
        }
      }
      if (s.acceptRule != null) {
        if (s.eofAcceptRule != s.acceptRule || s.eofTagCmd != s.finalTagCmd) {
          throw FormatException(
            'states[$i] has acceptRule=${s.acceptRule}, so eofAcceptRule '
            'and eofTagCmd must match acceptRule and finalTagCmd',
          );
        }
      }

      final seenClassIds = <int>{};
      for (final t in s.transitions) {
        if (t.classId < 1 || t.classId >= alphabet.classCount) {
          throw FormatException(
            'states[$i] transition classId (${t.classId}) out of bounds '
            '1..${alphabet.classCount - 1}',
          );
        }
        if (!seenClassIds.add(t.classId)) {
          throw FormatException(
            'states[$i] has duplicate transition for classId ${t.classId}',
          );
        }
        if (t.to != null && (t.to! < 0 || t.to! >= states.length)) {
          throw FormatException(
            'states[$i] transition target (${t.to}) out of bounds',
          );
        }
        if (t.tagCmd < 0 || t.tagCmd >= tagCommands.length) {
          throw FormatException(
            'states[$i] transition tagCmd (${t.tagCmd}) out of bounds',
          );
        }
        if (t.to == null && t.tagCmd != 0) {
          throw FormatException(
            'states[$i] dead transition (to == null) must have tagCmd == 0',
          );
        }
        if (t.lookaheadAcceptRule != null) {
          if (s.acceptRule != null) {
            throw FormatException(
              'states[$i] with acceptRule != null must not have transition '
              'lookaheadAcceptRule',
            );
          }
          if (t.lookaheadAcceptRule! < 0 ||
              t.lookaheadAcceptRule! >= rules.length) {
            throw FormatException(
              'states[$i] transition lookaheadAcceptRule '
              '(${t.lookaheadAcceptRule}) out of bounds',
            );
          }
        } else if (t.lookaheadTagCmd != 0) {
          throw FormatException(
            'states[$i] transition lookaheadTagCmd must be 0 when '
            'lookaheadAcceptRule is null',
          );
        }
        if (t.lookaheadTagCmd < 0 || t.lookaheadTagCmd >= tagCommands.length) {
          throw FormatException(
            'states[$i] transition lookaheadTagCmd (${t.lookaheadTagCmd}) '
            'out of bounds',
          );
        }
      }
    }
  }

  Map<String, Object?> toJson() => <String, Object?>{
    'format': format,
    'version': version,
    'unicode': unicode,
    if (unicodeIgnoreCaseWordBoundary) 'unicodeIgnoreCaseWordBoundary': true,
    'matchPolicy': matchPolicy.name,
    'alphabet': alphabet.toJson(),
    'registerCount': registerCount,
    'needsMarker': needsMarker,
    'rules': [for (final r in rules) r.toJson()],
    'startStates': startStates.toJson(),
    'tagCommands': [
      for (final cmd in tagCommands) [for (final op in cmd) op.toJson()],
    ],
    'states': [for (final s in states) s.toJson()],
  };

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is ScannerIr &&
          format == other.format &&
          version == other.version &&
          unicode == other.unicode &&
          unicodeIgnoreCaseWordBoundary ==
              other.unicodeIgnoreCaseWordBoundary &&
          matchPolicy == other.matchPolicy &&
          alphabet == other.alphabet &&
          registerCount == other.registerCount &&
          needsMarker == other.needsMarker &&
          _listEquals(rules, other.rules) &&
          startStates == other.startStates &&
          _listOfListsEquals(tagCommands, other.tagCommands) &&
          _listEquals(states, other.states);

  @override
  int get hashCode => Object.hash(
    format,
    version,
    unicode,
    unicodeIgnoreCaseWordBoundary,
    matchPolicy,
    alphabet,
    registerCount,
    needsMarker,
    Object.hashAll(rules),
    startStates,
    Object.hashAll(tagCommands.map(Object.hashAll)),
    Object.hashAll(states),
  );

  @override
  String toString() =>
      'ScannerIr(version: $version, unicode: $unicode, '
      'matchPolicy: ${matchPolicy.name}, rules: ${rules.length}, '
      'states: ${states.length}, registers: $registerCount)';
}

/// Match result produced by [interpretScannerIr].
@immutable
final class IrMatch {
  IrMatch({
    required this.ruleId,
    required this.start,
    required this.end,
    List<(int, int)?> captures = const <(int, int)?>[],
  }) : captures = List<(int, int)?>.unmodifiable(captures);

  /// Winning rule index into [ScannerIr.rules].
  final int ruleId;

  /// Inclusive UTF-16 start offset of the match.
  final int start;

  /// Exclusive UTF-16 end offset of the match (restored via `matchEndReg` for
  /// trailing lookahead rules).
  final int end;

  /// Capture spans aligned 1-to-1 with `ir.rules[ruleId].captures`.
  ///
  /// Each entry is `(startOffset, endOffset)` if matched, or `null` if the
  /// capture group did not participate in the match.
  final List<(int, int)?> captures;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is IrMatch &&
          ruleId == other.ruleId &&
          start == other.start &&
          end == other.end &&
          _listEquals(captures, other.captures);

  @override
  int get hashCode => Object.hash(ruleId, start, end, Object.hashAll(captures));

  @override
  String toString() =>
      'IrMatch(ruleId: $ruleId, start: $start, end: $end, captures: $captures)';
}

/// Reference interpreter executing [ir] at UTF-16 offset [start] in [input].
///
/// Assumes [ir] satisfies [ScannerIr.validate]. Throws [RangeError] if [start]
/// is outside `0..input.length`.
///
/// When [ScannerIr.unicode] and [stickySurrogateStepBack] are both `true` and
/// [start] sits between a lead (`0xD800..0xDBFF`) and trail (`0xDC00..0xDFFF`)
/// surrogate, implements Dart VM Irregexp's 2-branch
/// `OptionallyStepBackToLeadSurrogate` (trying `start - 1` first, falling back
/// to `start`).
IrMatch? interpretScannerIr(
  ScannerIr ir,
  String input,
  int start, {
  bool stickySurrogateStepBack = true,
}) {
  RangeError.checkValueInInterval(start, 0, input.length, 'start');
  if (ir.unicode &&
      stickySurrogateStepBack &&
      start > 0 &&
      start < input.length &&
      _isLeadSurrogate(input.codeUnitAt(start - 1)) &&
      _isTrailSurrogate(input.codeUnitAt(start))) {
    return _matchAt(ir, input, start - 1) ?? _matchAt(ir, input, start);
  }
  return _matchAt(ir, input, start);
}

IrMatch? _matchAt(ScannerIr ir, String input, int start) {
  final states = ir.states;
  final rules = ir.rules;
  final tagCommands = ir.tagCommands;
  final alphabet = ir.alphabet;
  final end = input.length;

  var state = _selectStartState(ir, input, start);
  var pos = start;
  var matchedRule = -1;
  var marker = -1;

  final registerCount = ir.registerCount;
  final regs = registerCount > 0
      ? (Int32List(registerCount)..fillRange(0, registerCount, -1))
      : null;

  final useEffectiveEnd =
      ir.matchPolicy == MatchPolicy.longestMatch &&
      rules.any((r) => r.matchEndReg != null);
  final bestRegs = (useEffectiveEnd && registerCount > 0)
      ? (Int32List(registerCount)..fillRange(0, registerCount, -1))
      : null;

  void recordAccept(int ruleId, int tagCmdId, int atPos) {
    if (tagCmdId != 0 && regs != null) {
      _execTagCmd(tagCommands[tagCmdId], atPos, regs);
    }
    if (useEffectiveEnd) {
      final meReg = rules[ruleId].matchEndReg;
      final candEnd = (meReg != null && regs != null && regs[meReg] >= 0)
          ? regs[meReg]
          : atPos;
      if (matchedRule < 0 ||
          candEnd > marker ||
          (candEnd == marker && ruleId <= matchedRule)) {
        matchedRule = ruleId;
        marker = candEnd;
        if (bestRegs != null && regs != null) {
          bestRegs.setAll(0, regs);
        }
      }
    } else {
      matchedRule = ruleId;
      marker = atPos;
    }
  }

  // 1. Initial start-state saveMarker check BEFORE `while (pos < end)`.
  final startState = states[state];
  if (startState.saveMarker) {
    recordAccept(startState.acceptRule!, startState.finalTagCmd, pos);
  }

  // 2. Main UTF-16 code-unit loop.
  var brokeEarly = false;
  while (pos < end) {
    final current = states[state];
    final ec = alphabet.classify(input.codeUnitAt(pos));
    final trans = current.transitionFor(ec);

    // Step A: Pre-step lookahead accept MUST run BEFORE consuming tagCmd.
    final laRule = trans?.lookaheadAcceptRule;
    if (laRule != null) {
      recordAccept(laRule, trans!.lookaheadTagCmd, pos);
    }

    // Step B: Dead transition (no arc or to == null).
    final nextStateId = trans?.to;
    if (nextStateId == null) {
      if (!current.saveMarker && laRule == null && current.acceptRule != null) {
        recordAccept(current.acceptRule!, current.finalTagCmd, pos);
      }
      brokeEarly = true;
      break;
    }

    // Step C: Consuming transition (execute tagCmd at current pos BEFORE pos++).
    final tagCmdId = trans!.tagCmd;
    if (tagCmdId != 0 && regs != null) {
      _execTagCmd(tagCommands[tagCmdId], pos, regs);
    }
    state = nextStateId;
    pos++;

    // Step D: Entering target state saveMarker check at new pos.
    final entered = states[state];
    if (entered.saveMarker) {
      recordAccept(entered.acceptRule!, entered.finalTagCmd, pos);
    }
  }

  // 3. EOF check (only if loop finished at `pos == end` without dead exit, and
  //    guarded by `!saveMarker` so non-idempotent eofTagCmd never runs twice).
  if (!brokeEarly) {
    final finalState = states[state];
    if (!finalState.saveMarker && finalState.eofAcceptRule != null) {
      recordAccept(finalState.eofAcceptRule!, finalState.eofTagCmd, pos);
    }
  }

  if (matchedRule < 0) {
    return null;
  }

  final winRule = rules[matchedRule];
  final winRegs = useEffectiveEnd ? bestRegs : regs;
  final int matchEnd;
  if (useEffectiveEnd) {
    matchEnd = marker;
  } else {
    final meReg = winRule.matchEndReg;
    matchEnd = (meReg != null && winRegs != null && winRegs[meReg] >= 0)
        ? winRegs[meReg]
        : marker;
  }

  final captures = <(int, int)?>[
    for (final cap in winRule.captures)
      if (winRegs != null &&
          winRegs[cap.startReg] >= 0 &&
          winRegs[cap.endReg] >= 0)
        (winRegs[cap.startReg], winRegs[cap.endReg])
      else
        null,
  ];

  return IrMatch(
    ruleId: matchedRule,
    start: start,
    end: matchEnd,
    captures: captures,
  );
}

int _selectStartState(ScannerIr ir, String input, int start) {
  final starts = ir.startStates;
  if (start == 0) {
    return starts.startOfInput;
  }
  final prev = input.codeUnitAt(start - 1);
  if (prev == 0x0A || prev == 0x0D || prev == 0x2028 || prev == 0x2029) {
    return starts.afterLineTerminator;
  }
  if (_isAsciiWordCodeUnit(prev)) {
    return starts.afterWord;
  }
  if (ir.unicode &&
      ir.unicodeIgnoreCaseWordBoundary &&
      (prev == 0x017F || prev == 0x212A)) {
    return starts.afterUnicodeIgnoreCaseWord;
  }
  if (ir.unicode && _isLeadSurrogate(prev)) {
    return starts.afterLeadSurrogate;
  }
  return starts.afterNonWord;
}

bool _isLeadSurrogate(int c) => c >= 0xD800 && c <= 0xDBFF;
bool _isTrailSurrogate(int c) => c >= 0xDC00 && c <= 0xDFFF;

bool _isAsciiWordCodeUnit(int c) =>
    (c >= 0x30 && c <= 0x39) ||
    (c >= 0x41 && c <= 0x5A) ||
    c == 0x5F ||
    (c >= 0x61 && c <= 0x7A);

void _execTagCmd(List<IrTagOp> ops, int pos, Int32List regs) {
  for (var i = 0; i < ops.length; i++) {
    final op = ops[i];
    switch (op.op) {
      case IrTagOpKind.setPos:
        regs[op.dst] = pos;
      case IrTagOpKind.setNeg:
        regs[op.dst] = -1;
      case IrTagOpKind.copy:
        regs[op.dst] = regs[op.src!];
    }
  }
}

// --- Codegen Binding Models (shared by M4 emitters & scanner_analyzer) ---

/// Return-type dispatch behavior of a `@ScanRule` action method.
enum RuleReturnKind {
  /// Returns non-nullable `T`: generated `scan()` returns the action result.
  value,

  /// Returns nullable `T?`: generated `scan()` returns if non-null, else
  /// continues scanning.
  nullableValue,

  /// Returns `void`: generated `scan()` executes the action and continues
  /// scanning (trivia skip or `Scanner<void>` push/sink).
  voidSkip,
}

/// Supported Dart parameter types bound to named capture groups `(?<name>...)`.
enum CaptureDartType {
  fileSpan,
  sourceSpan,
  string,
  intType,
  doubleType,
  bigIntType,
}

/// Describes one action-method parameter bound to a named capture group.
@immutable
final class CaptureParamBinding {
  const CaptureParamBinding({
    required this.paramName,
    required this.captureGroup,
    required this.dartType,
    required this.isNullable,
    this.isNamed = false,
    this.needsOverflowCheck = false,
  });

  /// Dart parameter name (also matching the named capture `(?<paramName>...)`).
  final String paramName;

  /// 1-based capture group index in the rule's regex AST / [IrRule.captures].
  final int captureGroup;

  /// Target Dart type for argument conversion.
  final CaptureDartType dartType;

  /// Whether the Dart parameter accepts `null` (required for optional captures).
  final bool isNullable;

  /// Whether the Dart parameter is a named parameter (`paramName: value`).
  final bool isNamed;

  /// Whether [CaptureDartType.intType] requires runtime 64-bit overflow
  /// wrapping via `parseIntCapture` (`false` when statically range-bounded).
  final bool needsOverflowCheck;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is CaptureParamBinding &&
          paramName == other.paramName &&
          captureGroup == other.captureGroup &&
          dartType == other.dartType &&
          isNullable == other.isNullable &&
          isNamed == other.isNamed &&
          needsOverflowCheck == other.needsOverflowCheck;

  @override
  int get hashCode => Object.hash(
    paramName,
    captureGroup,
    dartType,
    isNullable,
    isNamed,
    needsOverflowCheck,
  );

  @override
  String toString() =>
      'CaptureParamBinding($paramName, group: $captureGroup, '
      'type: ${dartType.name}, nullable: $isNullable, '
      'named: $isNamed, overflowCheck: $needsOverflowCheck)';
}

/// Describes one `@ScanRule` method binding aligned 1-to-1 with [ScannerIr.rules].
@immutable
final class RuleActionBinding {
  RuleActionBinding({
    required this.methodName,
    required this.returnKind,
    List<CaptureParamBinding> params = const <CaptureParamBinding>[],
  }) : params = List<CaptureParamBinding>.unmodifiable(params);

  /// Dart action method name on the user's `Scanner<T>` subclass.
  final String methodName;

  /// How generated `scan()` dispatches the return value of [methodName].
  final RuleReturnKind returnKind;

  /// Bound capture parameters in method declaration order.
  final List<CaptureParamBinding> params;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is RuleActionBinding &&
          methodName == other.methodName &&
          returnKind == other.returnKind &&
          _listEquals(params, other.params);

  @override
  int get hashCode =>
      Object.hash(methodName, returnKind, Object.hashAll(params));

  @override
  String toString() =>
      'RuleActionBinding($methodName, returnKind: ${returnKind.name}, '
      'params: $params)';
}

/// Parameter kind for forwarding a user scanner's super constructor via
/// `super.<name>`.
enum ConstructorParamKind {
  requiredPositional,
  optionalPositional,
  requiredNamed,
  optionalNamed,
}

/// Describes one parameter forwarded to the user scanner's super constructor
/// using Dart `super.<name>` syntax.
@immutable
final class ConstructorParamBinding {
  const ConstructorParamBinding({
    required this.name,
    required this.kind,
  });

  /// Parameter name matching the super constructor parameter.
  final String name;

  /// Positional/named and required/optional classification.
  final ConstructorParamKind kind;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is ConstructorParamBinding &&
          name == other.name &&
          kind == other.kind;

  @override
  int get hashCode => Object.hash(name, kind);

  @override
  String toString() => 'ConstructorParamBinding($name, ${kind.name})';
}

/// Complete class-level binding metadata consumed by M4 Dart emitters
/// (`emit_dart_code`, `emit_dart_table`, `emit_dart_regexp`).
@immutable
final class ScannerBindingSpec {
  ScannerBindingSpec({
    required this.className,
    required this.generatedClassName,
    required this.tokenType,
    required this.isVoidScanner,
    this.isTokenTypeNullable,
    this.constructorName = '_',
    this.hasSourceUrlParam = true,
    List<ConstructorParamBinding>? constructorParams,
    required List<RuleActionBinding> rules,
  }) : constructorParams = constructorParams == null
           ? null
           : List<ConstructorParamBinding>.unmodifiable(constructorParams),
       rules = List<RuleActionBinding>.unmodifiable(rules);

  /// User's abstract scanner class name (e.g. `'CalcScanner'`).
  final String className;

  /// Generated concrete subclass name (e.g. `'_\$CalcScanner'`).
  final String generatedClassName;

  /// Rendered Dart type string for `T` in `Scanner<T>` (e.g. `'Token'`, `'void'`).
  final String tokenType;

  /// `true` when extending `Scanner<void>` (push/sink scanner).
  final bool isVoidScanner;

  /// Optional override indicating [tokenType] is already nullable (for example
  /// `Null` or an alias to a nullable type) so `scan()` emits [tokenType]
  /// without appending `'?'`.
  final bool? isTokenTypeNullable;

  /// Super generative constructor name (e.g. `'_'` for `super._()`, or `''`
  /// for the unnamed constructor).
  final String constructorName;

  /// Whether the super constructor accepts `{Uri? sourceUrl}`.
  final bool hasSourceUrlParam;

  /// Optional explicit super-constructor parameter forwarding list.
  ///
  /// When `null` (default), emitters synthesize `super.source` plus optional
  /// `{super.sourceUrl}` when [hasSourceUrlParam] is `true`.
  final List<ConstructorParamBinding>? constructorParams;

  /// Per-rule method bindings aligned 1-to-1 with [ScannerIr.rules].
  final List<RuleActionBinding> rules;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is ScannerBindingSpec &&
          className == other.className &&
          generatedClassName == other.generatedClassName &&
          tokenType == other.tokenType &&
          isVoidScanner == other.isVoidScanner &&
          isTokenTypeNullable == other.isTokenTypeNullable &&
          constructorName == other.constructorName &&
          hasSourceUrlParam == other.hasSourceUrlParam &&
          _nullableListEquals(constructorParams, other.constructorParams) &&
          _listEquals(rules, other.rules);

  @override
  int get hashCode => Object.hash(
    className,
    generatedClassName,
    tokenType,
    isVoidScanner,
    isTokenTypeNullable,
    constructorName,
    hasSourceUrlParam,
    constructorParams == null ? null : Object.hashAll(constructorParams!),
    Object.hashAll(rules),
  );

  @override
  String toString() =>
      'ScannerBindingSpec($className -> $generatedClassName, '
      'tokenType: $tokenType, isVoidScanner: $isVoidScanner, '
      'rules: ${rules.length})';
}

// --- Private JSON & equality helpers ---

int _readInt(Map<String, Object?> json, String key) {
  final value = json[key];
  if (value is! int) {
    throw FormatException('Expected int for "$key", got ${value.runtimeType}');
  }
  return value;
}

int? _readNullableInt(Map<String, Object?> json, String key) {
  final value = json[key];
  if (value == null) {
    return null;
  }
  if (value is! int) {
    throw FormatException(
      'Expected int? for "$key", got ${value.runtimeType}',
    );
  }
  return value;
}

bool _readBool(Map<String, Object?> json, String key) {
  final value = json[key];
  if (value is! bool) {
    throw FormatException('Expected bool for "$key", got ${value.runtimeType}');
  }
  return value;
}

bool? _readOptionalBool(Map<String, Object?> json, String key) {
  if (!json.containsKey(key) || json[key] == null) {
    return null;
  }
  return _readBool(json, key);
}

String _readString(Map<String, Object?> json, String key) {
  final value = json[key];
  if (value is! String) {
    throw FormatException(
      'Expected String for "$key", got ${value.runtimeType}',
    );
  }
  return value;
}

String? _readNullableString(Map<String, Object?> json, String key) {
  final value = json[key];
  if (value == null) {
    return null;
  }
  if (value is! String) {
    throw FormatException(
      'Expected String? for "$key", got ${value.runtimeType}',
    );
  }
  return value;
}

List<Object?> _readList(Map<String, Object?> json, String key) =>
    _expectList(json[key], key);

List<Object?> _expectList(Object? value, String label) {
  if (value is! List<Object?>) {
    throw FormatException(
      'Expected List for "$label", got ${value.runtimeType}',
    );
  }
  return value;
}

Map<String, Object?> _readMap(Map<String, Object?> json, String key) =>
    _expectMap(json[key], key);

Map<String, Object?> _expectMap(Object? value, String label) {
  if (value is! Map<String, Object?>) {
    throw FormatException(
      'Expected Map<String, Object?> for "$label", got ${value.runtimeType}',
    );
  }
  return value;
}

MatchPolicy _parseMatchPolicy(String name) => switch (name) {
  'longestMatch' => MatchPolicy.longestMatch,
  'leftmostFirst' => MatchPolicy.leftmostFirst,
  _ => throw FormatException('Unknown matchPolicy "$name"'),
};

bool _nullableListEquals<T>(List<T>? a, List<T>? b) {
  if (identical(a, b)) {
    return true;
  }
  if (a == null || b == null) {
    return false;
  }
  return _listEquals(a, b);
}

bool _listEquals<T>(List<T> a, List<T> b) {
  if (identical(a, b)) {
    return true;
  }
  if (a.length != b.length) {
    return false;
  }
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) {
      return false;
    }
  }
  return true;
}

bool _listOfListsEquals<T>(List<List<T>> a, List<List<T>> b) {
  if (identical(a, b)) {
    return true;
  }
  if (a.length != b.length) {
    return false;
  }
  for (var i = 0; i < a.length; i++) {
    if (!_listEquals(a[i], b[i])) {
      return false;
    }
  }
  return true;
}
