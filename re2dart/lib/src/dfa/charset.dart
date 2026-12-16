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
import 'package:source_span/source_span.dart';

import '../syntax/ast.dart';
import '../third_party/unicode/unicode_tables.g.dart';
import 'ir.dart';

/// Thrown when compiling a regular-expression scanner fails a static check
/// or exceeds a configured automaton size bound.
@immutable
final class ScannerCompileException implements Exception {
  /// Creates a scanner compilation error.
  const ScannerCompileException(
    this.message, {
    this.span,
    this.ruleName,
    this.counterexample,
  });

  /// Human-readable diagnostic message.
  final String message;

  /// Optional source span pointing to the offending rule or pattern fragment.
  final SourceSpan? span;

  /// Optional name of the rule associated with this failure.
  final String? ruleName;

  /// Optional shortest counterexample string (populated by typed-capture
  /// subset verification failures).
  final String? counterexample;

  @override
  String toString() {
    final buffer = StringBuffer();
    if (ruleName != null) {
      buffer.write("Rule '$ruleName': ");
    }
    buffer.write(message);
    if (counterexample != null) {
      buffer.write(
        ' (counterexample: "${_escapeCounterexample(counterexample!)}")',
      );
    }
    final detail = buffer.toString();
    final s = span;
    if (s == null) {
      return 'ScannerCompileException: $detail';
    }
    // Guard against package:source_span 1.10.2 Highlighter RangeError when a
    // span ends on a bare '\r' or splits '\r\n'.
    try {
      return 'ScannerCompileException: ${s.message(detail)}';
    } on Object {
      return 'ScannerCompileException at ${s.start.toolString}: $detail';
    }
  }
}

String _escapeCounterexample(String text) {
  final buffer = StringBuffer();
  for (var i = 0; i < text.length; i++) {
    final u = text.codeUnitAt(i);
    if (u == 0x5C) {
      buffer.write(r'\\');
    } else if (u == 0x22) {
      buffer.write(r'\"');
    } else if (u == 0x0A) {
      buffer.write(r'\n');
    } else if (u == 0x0D) {
      buffer.write(r'\r');
    } else if (u == 0x09) {
      buffer.write(r'\t');
    } else if (_isLeadSurrogateUnit(u) &&
        i + 1 < text.length &&
        _isTrailSurrogateUnit(text.codeUnitAt(i + 1))) {
      buffer.writeCharCode(u);
      buffer.writeCharCode(text.codeUnitAt(i + 1));
      i++;
    } else if (u < 0x20 || u == 0x7F || (u >= 0xD800 && u <= 0xDFFF)) {
      buffer.write(r'\u');
      buffer.write(u.toRadixString(16).padLeft(4, '0'));
    } else {
      buffer.writeCharCode(u);
    }
  }
  return buffer.toString();
}

// ---------------------------------------------------------------------------
// Built-in ECMA-262 character class constants
// ---------------------------------------------------------------------------

/// ASCII digits `\d`: `[0x30..0x39]`.
const List<CodePointRange> _asciiDigitRanges = <CodePointRange>[
  CodePointRange(0x30, 0x3A),
];

/// ECMA-262 `WhiteSpace ∪ LineTerminator` (`\s`, all 25 BMP code points).
const List<CodePointRange> _ecmaWhitespaceRanges = <CodePointRange>[
  CodePointRange(0x09, 0x0E), // \t \n \v \f \r
  CodePointRange.single(0x20), // SPACE
  CodePointRange.single(0xA0), // NO-BREAK SPACE
  CodePointRange.single(0x1680), // OGHAM SPACE MARK
  CodePointRange(0x2000, 0x200B), // EN QUAD .. HAIR SPACE
  CodePointRange(0x2028, 0x202A), // LINE SEPARATOR, PARAGRAPH SEPARATOR
  CodePointRange.single(0x202F), // NARROW NO-BREAK SPACE
  CodePointRange.single(0x205F), // MEDIUM MATHEMATICAL SPACE
  CodePointRange.single(0x3000), // IDEOGRAPHIC SPACE
  CodePointRange.single(0xFEFF), // BOM / ZWNBSP
];

/// ECMA-262 `LineTerminator`: `\n`, `\r`, `\u2028`, `\u2029`.
const List<CodePointRange> _lineTerminatorRanges = <CodePointRange>[
  CodePointRange.single(0x0A),
  CodePointRange.single(0x0D),
  CodePointRange(0x2028, 0x202A),
];

/// ASCII word characters `[0-9A-Z_a-z]`.
const List<CodePointRange> _asciiWordRanges = <CodePointRange>[
  CodePointRange(0x30, 0x3A),
  CodePointRange(0x41, 0x5B),
  CodePointRange.single(0x5F),
  CodePointRange(0x61, 0x7B),
];

/// ECMA-262 `/iu` word characters `[0-9A-Z_a-z] ∪ {U+017F, U+212A}`.
const List<CodePointRange> _unicodeIgnoreCaseWordRanges = <CodePointRange>[
  CodePointRange(0x30, 0x3A),
  CodePointRange(0x41, 0x5B),
  CodePointRange.single(0x5F),
  CodePointRange(0x61, 0x7B),
  CodePointRange.single(0x017F), // LATIN SMALL LETTER LONG S (ſ)
  CodePointRange.single(0x212A), // KELVIN SIGN (K)
];

const int _leadSurrogateStart = 0xD800;
const int _leadSurrogateEnd = 0xDC00;
const int _trailSurrogateStart = 0xDC00;
const int _trailSurrogateEnd = 0xE000;

bool _isLineTerminatorUnit(int u) =>
    u == 0x0A || u == 0x0D || u == 0x2028 || u == 0x2029;

bool _isAsciiWordUnit(int u) =>
    (u >= 0x30 && u <= 0x39) ||
    (u >= 0x41 && u <= 0x5A) ||
    u == 0x5F ||
    (u >= 0x61 && u <= 0x7A);

bool _isUnicodeIgnoreCaseWordUnit(int u) =>
    _isAsciiWordUnit(u) || u == 0x017F || u == 0x212A;

bool _isLeadSurrogateUnit(int u) =>
    u >= _leadSurrogateStart && u < _leadSurrogateEnd;

bool _isTrailSurrogateUnit(int u) =>
    u >= _trailSurrogateStart && u < _trailSurrogateEnd;

// ---------------------------------------------------------------------------
// 16-bit UTF-16 unit ranges & lowered AST
// ---------------------------------------------------------------------------

/// A non-empty half-open UTF-16 code-unit interval `[start, end)`.
///
/// Always satisfies `0 <= start < end <= 0x10000`.
@immutable
final class UnitRange implements Comparable<UnitRange> {
  /// Creates a half-open UTF-16 code-unit interval `[start, end)`.
  const UnitRange(this.start, this.end)
    : assert(start >= 0, 'start must be non-negative'),
      assert(start < end, 'start must be strictly less than end'),
      assert(end <= maxBmpCodeUnit, 'end must not exceed 0x10000');

  /// Creates a single-code-unit interval `[codeUnit, codeUnit + 1)`.
  const UnitRange.single(int codeUnit) : this(codeUnit, codeUnit + 1);

  /// Inclusive lower bound (`0..0xFFFF`).
  final int start;

  /// Exclusive upper bound (`1..0x10000`).
  final int end;

  /// Number of UTF-16 code units in `[start, end)`.
  int get length => end - start;

  /// Returns `true` if [codeUnit] lies within `[start, end)`.
  bool contains(int codeUnit) => codeUnit >= start && codeUnit < end;

  @override
  int compareTo(UnitRange other) {
    final cmp = start.compareTo(other.start);
    return cmp != 0 ? cmp : end.compareTo(other.end);
  }

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is UnitRange && start == other.start && end == other.end;

  @override
  int get hashCode => Object.hash(start, end);

  @override
  String toString() =>
      'UnitRange(0x${start.toRadixString(16)}, 0x${end.toRadixString(16)})';
}

bool _isNormalizedUnitRanges(List<UnitRange> ranges) {
  for (var i = 1; i < ranges.length; i++) {
    if (ranges[i - 1].end >= ranges[i].start) {
      return false;
    }
  }
  return true;
}

/// Returns a sorted, strictly disjoint, coalesced list of [UnitRange]s.
///
/// Touching intervals such as `[0, 5)` and `[5, 10)` are merged into `[0, 10)`.
List<UnitRange> normalizeUnitRanges(Iterable<UnitRange> ranges) {
  if (ranges is List<UnitRange>) {
    if (ranges.isEmpty) {
      return <UnitRange>[];
    }
    if (_isNormalizedUnitRanges(ranges)) {
      return List<UnitRange>.of(ranges);
    }
  }
  final sorted = List<UnitRange>.of(ranges);
  if (sorted.isEmpty) {
    return sorted;
  }
  sorted.sort();
  final result = <UnitRange>[];
  var curStart = sorted[0].start;
  var curEnd = sorted[0].end;
  for (var i = 1; i < sorted.length; i++) {
    final r = sorted[i];
    if (r.start <= curEnd) {
      if (r.end > curEnd) {
        curEnd = r.end;
      }
    } else {
      result.add(UnitRange(curStart, curEnd));
      curStart = r.start;
      curEnd = r.end;
    }
  }
  result.add(UnitRange(curStart, curEnd));
  return result;
}

/// Canonical immutable set of normalized [UnitRange]s with structural equality.
@immutable
final class UnitRangeSet {
  /// Creates a [UnitRangeSet] by normalizing [ranges].
  factory UnitRangeSet(Iterable<UnitRange> ranges) => UnitRangeSet._normalized(
    List<UnitRange>.unmodifiable(normalizeUnitRanges(ranges)),
  );

  const UnitRangeSet._normalized(this.ranges);

  /// Normalized, unmodifiable list of UTF-16 [UnitRange]s.
  final List<UnitRange> ranges;

  /// Returns `true` if this set contains no code units.
  bool get isEmpty => ranges.isEmpty;

  /// Returns `true` if this set contains at least one code unit.
  bool get isNotEmpty => ranges.isNotEmpty;

  @override
  bool operator ==(Object other) {
    if (identical(this, other)) return true;
    if (other is! UnitRangeSet || ranges.length != other.ranges.length) {
      return false;
    }
    for (var i = 0; i < ranges.length; i++) {
      if (ranges[i] != other.ranges[i]) return false;
    }
    return true;
  }

  @override
  int get hashCode => Object.hashAll(ranges);

  @override
  String toString() => 'UnitRangeSet($ranges)';
}

const UnitRangeSet _lineTerminatorUnitSet = UnitRangeSet._normalized(
  <UnitRange>[
    UnitRange.single(0x0A),
    UnitRange.single(0x0D),
    UnitRange(0x2028, 0x202A),
  ],
);

const UnitRangeSet _asciiWordUnitSet = UnitRangeSet._normalized(
  <UnitRange>[
    UnitRange(0x30, 0x3A),
    UnitRange(0x41, 0x5B),
    UnitRange.single(0x5F),
    UnitRange(0x61, 0x7B),
  ],
);

const UnitRangeSet _unicodeIgnoreCaseWordUnitSet = UnitRangeSet._normalized(
  <UnitRange>[
    UnitRange(0x30, 0x3A),
    UnitRange(0x41, 0x5B),
    UnitRange.single(0x5F),
    UnitRange(0x61, 0x7B),
    UnitRange.single(0x017F),
    UnitRange.single(0x212A),
  ],
);

const UnitRangeSet _leadSurrogateUnitSet = UnitRangeSet._normalized(
  <UnitRange>[UnitRange(_leadSurrogateStart, _leadSurrogateEnd)],
);

const UnitRangeSet _trailSurrogateUnitSet = UnitRangeSet._normalized(
  <UnitRange>[UnitRange(_trailSurrogateStart, _trailSurrogateEnd)],
);

/// Zero-width assertion kinds in the lowered UTF-16 AST.
enum LoweredAssertionKind {
  /// Matches at `pos == 0`.
  startOfInput,

  /// Matches at `pos == 0` or immediately after an ECMA-262 `LineTerminator`.
  startOfLine,

  /// Matches at `pos == input.length` (`eofClass`).
  endOfInput,

  /// Matches at `pos == input.length` or immediately before a `LineTerminator`.
  endOfLine,

  /// ASCII `\b` (`[0-9A-Z_a-z]` word boundary).
  wordBoundaryAscii,

  /// ASCII `\B` (`[0-9A-Z_a-z]` non-word boundary).
  nonWordBoundaryAscii,

  /// ECMA-262 `/iu` `\b` (`[0-9A-Z_a-z] ∪ {U+017F, U+212A}` word boundary).
  wordBoundaryUnicodeIgnoreCase,

  /// ECMA-262 `/iu` `\B` (`[0-9A-Z_a-z] ∪ {U+017F, U+212A}` non-word boundary).
  nonWordBoundaryUnicodeIgnoreCase,

  /// Succeeds iff next code unit is EOF or NOT a trail surrogate `0xDC00..0xDFFF`.
  notTrailSurrogate,

  /// Succeeds iff previous code unit is start-of-input or NOT a lead surrogate
  /// `0xD800..0xDBFF`.
  notAfterLeadSurrogate,
}

/// Base sealed class for the lowered 16-bit UTF-16 regular-expression AST.
@immutable
sealed class LoweredNode {
  const LoweredNode();
}

/// Matches the empty string (`ε`, zero UTF-16 code units).
@immutable
final class LoweredEmpty extends LoweredNode {
  /// Creates an empty-string lowered node.
  const LoweredEmpty();

  @override
  bool operator ==(Object other) =>
      identical(this, other) || other is LoweredEmpty;

  @override
  int get hashCode => (LoweredEmpty).hashCode;

  @override
  String toString() => 'LoweredEmpty()';
}

/// Matches the empty language (`∅`, never succeeds).
///
/// Emitted from empty character classes (`[]`, `[^\s\S]`, `\P{Any}`) and empty
/// alternations. Distinct from [LoweredEmpty].
@immutable
final class LoweredNever extends LoweredNode {
  /// Creates an empty-language lowered node.
  const LoweredNever();

  @override
  bool operator ==(Object other) =>
      identical(this, other) || other is LoweredNever;

  @override
  int get hashCode => (LoweredNever).hashCode;

  @override
  String toString() => 'LoweredNever()';
}

/// Consumes a single UTF-16 code unit contained in [ranges].
@immutable
final class LoweredUnitRange extends LoweredNode {
  /// Creates a UTF-16 unit-range node from non-empty [ranges].
  factory LoweredUnitRange(List<UnitRange> ranges) {
    final normalized = normalizeUnitRanges(ranges);
    if (normalized.isEmpty) {
      throw ArgumentError.value(
        ranges,
        'ranges',
        'LoweredUnitRange requires at least one UnitRange; use LoweredNever for empty sets',
      );
    }
    return LoweredUnitRange._normalized(
      List<UnitRange>.unmodifiable(normalized),
    );
  }

  const LoweredUnitRange._normalized(this.ranges)
    : assert(ranges.length > 0, 'ranges must be non-empty');

  /// Sorted, strictly disjoint, coalesced, non-empty UTF-16 code-unit ranges.
  final List<UnitRange> ranges;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is LoweredUnitRange && _unitRangeListEquals(ranges, other.ranges);

  @override
  int get hashCode => Object.hash(LoweredUnitRange, Object.hashAll(ranges));

  @override
  String toString() => 'LoweredUnitRange($ranges)';
}

/// Ordered concatenation of [children].
@immutable
final class LoweredSequence extends LoweredNode {
  /// Creates a lowered sequence node.
  LoweredSequence(List<LoweredNode> children)
    : children = List<LoweredNode>.unmodifiable(children);

  /// Children matched in left-to-right order.
  final List<LoweredNode> children;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is LoweredSequence && _nodeListEquals(children, other.children);

  @override
  int get hashCode => Object.hash(LoweredSequence, Object.hashAll(children));

  @override
  String toString() => 'LoweredSequence($children)';
}

/// Ordered alternation of [alternatives] (left-to-right priority).
@immutable
final class LoweredAlternation extends LoweredNode {
  /// Creates a lowered alternation node.
  LoweredAlternation(List<LoweredNode> alternatives)
    : alternatives = List<LoweredNode>.unmodifiable(alternatives);

  /// Alternatives ordered from highest to lowest priority.
  final List<LoweredNode> alternatives;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is LoweredAlternation &&
          _nodeListEquals(alternatives, other.alternatives);

  @override
  int get hashCode =>
      Object.hash(LoweredAlternation, Object.hashAll(alternatives));

  @override
  String toString() => 'LoweredAlternation($alternatives)';
}

/// Bounded or unbounded repetition of [body].
@immutable
final class LoweredQuantifier extends LoweredNode {
  /// Creates a lowered quantifier node.
  const LoweredQuantifier(
    this.body, {
    required this.min,
    required this.max,
    required this.greedy,
  }) : assert(min >= 0, 'min must be non-negative'),
       assert(max == null || max >= min, 'max must be null or >= min');

  /// Repeated sub-expression.
  final LoweredNode body;

  /// Minimum mandatory repetitions (`>= 0`).
  final int min;

  /// Maximum repetitions (`null` for unbounded, otherwise `>= min`).
  final int? max;

  /// `true` for greedy quantifiers, `false` for reluctant (`?`) quantifiers.
  final bool greedy;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is LoweredQuantifier &&
          body == other.body &&
          min == other.min &&
          max == other.max &&
          greedy == other.greedy;

  @override
  int get hashCode => Object.hash(LoweredQuantifier, body, min, max, greedy);

  @override
  String toString() =>
      'LoweredQuantifier($body, min: $min, max: $max, greedy: $greedy)';
}

/// Capturing group wrapper preserving 1-based [index] and optional [name].
@immutable
final class LoweredCapture extends LoweredNode {
  /// Creates a lowered capturing group node.
  const LoweredCapture({
    required this.index,
    required this.name,
    required this.body,
  }) : assert(index >= 1, 'capture index must be >= 1');

  /// 1-based capturing group index.
  final int index;

  /// Optional capture group name (`null` for unnamed groups).
  final String? name;

  /// Lowered body of the capturing group.
  final LoweredNode body;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is LoweredCapture &&
          index == other.index &&
          name == other.name &&
          body == other.body;

  @override
  int get hashCode => Object.hash(LoweredCapture, index, name, body);

  @override
  String toString() =>
      'LoweredCapture(index: $index, name: $name, body: $body)';
}

/// Zero-width assertion node.
@immutable
final class LoweredAssertion extends LoweredNode {
  /// Creates a lowered assertion node.
  const LoweredAssertion(this.kind);

  /// Kind of zero-width assertion.
  final LoweredAssertionKind kind;

  @override
  bool operator ==(Object other) =>
      identical(this, other) || other is LoweredAssertion && kind == other.kind;

  @override
  int get hashCode => Object.hash(LoweredAssertion, kind);

  @override
  String toString() => 'LoweredAssertion(${kind.name})';
}

/// Trailing positive lookahead `(?=body)`.
@immutable
final class LoweredLookahead extends LoweredNode {
  /// Creates a lowered trailing positive lookahead node.
  const LoweredLookahead(this.body);

  /// Lowered lookahead body.
  final LoweredNode body;

  @override
  bool operator ==(Object other) =>
      identical(this, other) || other is LoweredLookahead && body == other.body;

  @override
  int get hashCode => Object.hash(LoweredLookahead, body);

  @override
  String toString() => 'LoweredLookahead($body)';
}

// ---------------------------------------------------------------------------
// 4-Bucket UTF-16 Lowering + 2-Pass Prefix/Reverse-Suffix Trie
// ---------------------------------------------------------------------------

/// Lowers a canonicalized [CodePointRange] list into a UTF-16 [LoweredNode].
///
/// When [unicode] is `false`, every code point must lie in `[0, 0x10000)` and
/// is lowered directly to a [LoweredUnitRange] with zero surrogate guards.
///
/// When [unicode] is `true`, splits [ranges] into 4 mutually exclusive UTF-16
/// buckets:
/// 1. Non-surrogate BMP `[0x0000, 0xD800) ∪ [0xE000, 0x10000)`.
/// 2. Supplementary astral `[0x10000, 0x110000)` via continuity splitting
///    (`<= 3` rectangular pairs per interval) followed by a Myhill-Nerode
///    optimal 2-pass prefix-merge + reverse-suffix trie yielding pairwise
///    disjoint lead-surrogate sets.
/// 3. Lone lead surrogates `[0xD800, 0xDC00)` guarded by
///    [LoweredAssertionKind.notTrailSurrogate].
/// 4. Lone trail surrogates `[0xDC00, 0xE000)` guarded by
///    [LoweredAssertionKind.notAfterLeadSurrogate].
LoweredNode lowerCodePointRangesToUtf16(
  List<CodePointRange> ranges, {
  required bool unicode,
}) {
  final norm = normalizeRanges(ranges);
  if (norm.isEmpty) {
    return const LoweredNever();
  }

  if (!unicode) {
    if (norm.last.end > maxBmpCodeUnit) {
      throw ScannerCompileException(
        'Code point U+${(norm.last.end - 1).toRadixString(16).toUpperCase()} '
        'exceeds 16-bit UTF-16 range when unicode is false',
      );
    }
    return LoweredUnitRange._normalized(
      List<UnitRange>.unmodifiable(<UnitRange>[
        for (final r in norm) UnitRange(r.start, r.end),
      ]),
    );
  }

  final bmp = <UnitRange>[];
  final astral = <CodePointRange>[];
  final lead = <UnitRange>[];
  final trail = <UnitRange>[];

  for (final r in norm) {
    final s = r.start;
    final e = r.end;

    // Bucket 1a: [0x0000, 0xD800)
    if (s < _leadSurrogateStart) {
      final hi = e < _leadSurrogateStart ? e : _leadSurrogateStart;
      bmp.add(UnitRange(s, hi));
    }

    // Bucket 3: [0xD800, 0xDC00)
    if (s < _leadSurrogateEnd && e > _leadSurrogateStart) {
      final lo = s > _leadSurrogateStart ? s : _leadSurrogateStart;
      final hi = e < _leadSurrogateEnd ? e : _leadSurrogateEnd;
      lead.add(UnitRange(lo, hi));
    }

    // Bucket 4: [0xDC00, 0xE000)
    if (s < _trailSurrogateEnd && e > _trailSurrogateStart) {
      final lo = s > _trailSurrogateStart ? s : _trailSurrogateStart;
      final hi = e < _trailSurrogateEnd ? e : _trailSurrogateEnd;
      trail.add(UnitRange(lo, hi));
    }

    // Bucket 1b: [0xE000, 0x10000)
    if (s < maxBmpCodeUnit && e > _trailSurrogateEnd) {
      final lo = s > _trailSurrogateEnd ? s : _trailSurrogateEnd;
      final hi = e < maxBmpCodeUnit ? e : maxBmpCodeUnit;
      bmp.add(UnitRange(lo, hi));
    }

    // Bucket 2: [0x10000, 0x110000)
    if (e > maxBmpCodeUnit) {
      final lo = s > maxBmpCodeUnit ? s : maxBmpCodeUnit;
      astral.add(CodePointRange(lo, e));
    }
  }

  final branches = <LoweredNode>[];

  // Bucket 1: Non-surrogate BMP.
  if (bmp.isNotEmpty) {
    branches.add(
      LoweredUnitRange._normalized(List<UnitRange>.unmodifiable(bmp)),
    );
  }

  // Bucket 2: Astral continuity splitting + 2-pass prefix/reverse-suffix trie.
  if (astral.isNotEmpty) {
    _appendAstralBranches(astral, branches);
  }

  // Bucket 3: Lone lead surrogates.
  if (lead.isNotEmpty) {
    branches.add(
      LoweredSequence(<LoweredNode>[
        LoweredUnitRange._normalized(List<UnitRange>.unmodifiable(lead)),
        const LoweredAssertion(LoweredAssertionKind.notTrailSurrogate),
      ]),
    );
  }

  // Bucket 4: Lone trail surrogates.
  if (trail.isNotEmpty) {
    branches.add(
      LoweredSequence(<LoweredNode>[
        const LoweredAssertion(LoweredAssertionKind.notAfterLeadSurrogate),
        LoweredUnitRange._normalized(List<UnitRange>.unmodifiable(trail)),
      ]),
    );
  }

  if (branches.isEmpty) {
    return const LoweredNever();
  }
  if (branches.length == 1) {
    return branches[0];
  }
  return LoweredAlternation(branches);
}

void _appendAstralBranches(
  List<CodePointRange> astral,
  List<LoweredNode> branches,
) {
  // Pass A: Continuity splitting (<= 3 rectangular pairs per interval) +
  // prefix merge by exact lead UnitRange. Because `astral` is normalized
  // (disjoint & coalesced), all resulting lead UnitRange keys are pairwise
  // disjoint.
  final byLead = <UnitRange, List<UnitRange>>{};

  void addPair(UnitRange leadRange, UnitRange trailRange) {
    final list = byLead[leadRange];
    if (list != null) {
      list.add(trailRange);
    } else {
      byLead[leadRange] = <UnitRange>[trailRange];
    }
  }

  const fullTrail = UnitRange(_trailSurrogateStart, _trailSurrogateEnd);

  for (final r in astral) {
    final lo = r.start - maxBmpCodeUnit;
    final hi = r.end - 1 - maxBmpCodeUnit;
    var lLead = _leadSurrogateStart + (lo >> 10);
    final lTrail = _trailSurrogateStart + (lo & 0x3FF);
    final hLead = _leadSurrogateStart + (hi >> 10);
    final hTrail = _trailSurrogateStart + (hi & 0x3FF);

    if (lLead == hLead) {
      addPair(UnitRange(lLead, lLead + 1), UnitRange(lTrail, hTrail + 1));
    } else {
      if (lTrail > _trailSurrogateStart) {
        addPair(
          UnitRange(lLead, lLead + 1),
          UnitRange(lTrail, _trailSurrogateEnd),
        );
        lLead++;
      }
      if (hTrail == _trailSurrogateEnd - 1) {
        addPair(UnitRange(lLead, hLead + 1), fullTrail);
      } else {
        if (lLead < hLead) {
          addPair(UnitRange(lLead, hLead), fullTrail);
        }
        addPair(
          UnitRange(hLead, hLead + 1),
          UnitRange(_trailSurrogateStart, hTrail + 1),
        );
      }
    }
  }

  // Pass B: Reverse range-suffix trie grouping disjoint leads that share the
  // exact same normalized trail UnitRangeSet.
  final byTrailSet = <UnitRangeSet, List<UnitRange>>{};
  byLead.forEach((leadRange, trailRanges) {
    final trailSet = UnitRangeSet(trailRanges);
    final leads = byTrailSet[trailSet];
    if (leads != null) {
      leads.add(leadRange);
    } else {
      byTrailSet[trailSet] = <UnitRange>[leadRange];
    }
  });

  final merged = <(UnitRangeSet, UnitRangeSet)>[];
  byTrailSet.forEach((trailSet, leadRanges) {
    merged.add((UnitRangeSet(leadRanges), trailSet));
  });

  // Deterministic canonical order by smallest lead code unit (strictly unique
  // because all leadSets are pairwise disjoint).
  merged.sort(
    (a, b) => a.$1.ranges.first.start.compareTo(b.$1.ranges.first.start),
  );

  for (final (leadSet, trailSet) in merged) {
    branches.add(
      LoweredSequence(<LoweredNode>[
        LoweredUnitRange._normalized(leadSet.ranges),
        LoweredUnitRange._normalized(trailSet.ranges),
      ]),
    );
  }
}

// ---------------------------------------------------------------------------
// Exact ECMA-262 Case-Folding Algebra & RegexNode -> LoweredNode Lowering
// ---------------------------------------------------------------------------

/// Lowers a parsed [RegexNode] AST into a 16-bit UTF-16 [LoweredNode] AST
/// applying exact ECMA-262 case-folding algebra and 4-bucket Unicode lowering.
///
/// Preserves every [LoweredCapture] wrapper even when its body lowers to
/// [LoweredNever] or appears inside a `{0}` quantifier so downstream TNFA
/// construction pre-scans every declared capture group `1..N`.
LoweredNode lowerRegexToUtf16(
  RegexNode ast, {
  required bool unicode,
  required bool caseSensitive,
  required bool dotAll,
}) {
  final universe = unicode ? maxUnicodeCodePoint : maxBmpCodeUnit;

  List<CodePointRange> fold(List<CodePointRange> ranges) {
    if (caseSensitive || ranges.isEmpty) {
      return ranges;
    }
    return unicode
        ? foldCodePointsUnicode(ranges)
        : foldCodePointsLegacy(ranges);
  }

  LoweredNode lower(RegexNode node) {
    switch (node) {
      case EmptyNode():
        return const LoweredEmpty();

      case LiteralNode(:final codePoint):
        if (!unicode && codePoint >= maxBmpCodeUnit) {
          throw ScannerCompileException(
            'Code point U+${codePoint.toRadixString(16).toUpperCase()} '
            'exceeds 16-bit UTF-16 range when unicode is false',
          );
        }
        final folded = fold(<CodePointRange>[CodePointRange.single(codePoint)]);
        return lowerCodePointRangesToUtf16(folded, unicode: unicode);

      case DotNode():
        // None of the 4 ECMA-262 LineTerminators participate in case folding.
        final ranges = dotAll
            ? <CodePointRange>[CodePointRange(0, universe)]
            : complementRanges(_lineTerminatorRanges, maxCodePoint: universe);
        return lowerCodePointRangesToUtf16(ranges, unicode: unicode);

      case CharClassNode(:final items, :final negated):
        final collected = <CodePointRange>[];
        for (final item in items) {
          switch (item) {
            case CharClassLiteral(:final codePoint):
              if (!unicode && codePoint >= maxBmpCodeUnit) {
                throw ScannerCompileException(
                  'Code point U+${codePoint.toRadixString(16).toUpperCase()} '
                  'exceeds 16-bit UTF-16 range when unicode is false',
                );
              }
              collected.add(CodePointRange.single(codePoint));

            case CharClassRange(:final from, :final to):
              if (!unicode && to >= maxBmpCodeUnit) {
                throw ScannerCompileException(
                  'Character class range U+${from.toRadixString(16).toUpperCase()}'
                  '-U+${to.toRadixString(16).toUpperCase()} exceeds 16-bit '
                  'UTF-16 range when unicode is false',
                );
              }
              collected.add(item.toCodePointRange());

            case CharClassShorthand(:final kind):
              switch (kind) {
                case ShorthandClass.digit:
                  collected.addAll(_asciiDigitRanges);
                case ShorthandClass.nonDigit:
                  collected.addAll(
                    complementRanges(_asciiDigitRanges, maxCodePoint: universe),
                  );
                case ShorthandClass.whitespace:
                  collected.addAll(_ecmaWhitespaceRanges);
                case ShorthandClass.nonWhitespace:
                  collected.addAll(
                    complementRanges(
                      _ecmaWhitespaceRanges,
                      maxCodePoint: universe,
                    ),
                  );
                case ShorthandClass.word:
                  collected.addAll(_asciiWordRanges);
                case ShorthandClass.nonWord:
                  // Under /iu, \W complements AFTER folding \w (so ſ and K
                  // are excluded). Under legacy /i or case-sensitive modes,
                  // \W complements ASCII \w over `universe`.
                  if (unicode && !caseSensitive) {
                    collected.addAll(
                      complementRanges(
                        _unicodeIgnoreCaseWordRanges,
                        maxCodePoint: maxUnicodeCodePoint,
                      ),
                    );
                  } else {
                    collected.addAll(
                      complementRanges(
                        _asciiWordRanges,
                        maxCodePoint: universe,
                      ),
                    );
                  }
              }

            case CharClassUnicodeProperty(
              :final name,
              :final value,
              negated: final propNegated,
            ):
              if (!unicode) {
                throw ScannerCompileException(
                  'Unicode property escape '
                  '${propNegated ? r"\P" : r"\p"}'
                  '{${value == null ? name : "$name=$value"}} '
                  'requires unicode: true',
                );
              }
              final propRanges = lookupUnicodeProperty(name, value);
              if (propRanges == null) {
                throw ScannerCompileException(
                  'Unknown Unicode property '
                  '${value == null ? name : "$name=$value"}',
                );
              }
              // \P{...} complements BEFORE the outer case-fold step!
              if (propNegated) {
                collected.addAll(
                  complementRanges(
                    propRanges,
                    maxCodePoint: maxUnicodeCodePoint,
                  ),
                );
              } else {
                collected.addAll(propRanges);
              }
          }
        }

        // Step 2: Normalize union of expanded items.
        final raw = normalizeRanges(collected);
        // Step 3: Case-fold the positive item union.
        final folded = fold(raw);
        // Step 4: Outer bracket negation complements AFTER case-folding.
        final finalRanges = negated
            ? complementRanges(folded, maxCodePoint: universe)
            : folded;
        return lowerCodePointRangesToUtf16(finalRanges, unicode: unicode);

      case SequenceNode(:final children):
        if (children.isEmpty) {
          return const LoweredEmpty();
        }
        final lowered = <LoweredNode>[];
        for (final child in children) {
          final l = lower(child);
          if (l is! LoweredEmpty) {
            lowered.add(l);
          }
        }
        if (lowered.isEmpty) {
          return const LoweredEmpty();
        }
        if (lowered.length == 1) {
          return lowered[0];
        }
        return LoweredSequence(lowered);

      case AlternationNode(:final alternatives):
        if (alternatives.isEmpty) {
          return const LoweredNever();
        }
        if (alternatives.length == 1) {
          return lower(alternatives[0]);
        }
        return LoweredAlternation(<LoweredNode>[
          for (final alt in alternatives) lower(alt),
        ]);

      case QuantifierNode(:final body, :final min, :final max, :final greedy):
        return LoweredQuantifier(
          lower(body),
          min: min,
          max: max,
          greedy: greedy,
        );

      case CaptureNode(:final index, :final name, :final body):
        // Always preserve LoweredCapture even if `body` lowers to LoweredNever.
        return LoweredCapture(index: index, name: name, body: lower(body));

      case AssertionNode(:final kind):
        final loweredKind = switch (kind) {
          AssertionKind.startOfInput => LoweredAssertionKind.startOfInput,
          AssertionKind.startOfLine => LoweredAssertionKind.startOfLine,
          AssertionKind.endOfInput => LoweredAssertionKind.endOfInput,
          AssertionKind.endOfLine => LoweredAssertionKind.endOfLine,
          AssertionKind.wordBoundary =>
            (unicode && !caseSensitive)
                ? LoweredAssertionKind.wordBoundaryUnicodeIgnoreCase
                : LoweredAssertionKind.wordBoundaryAscii,
          AssertionKind.nonWordBoundary =>
            (unicode && !caseSensitive)
                ? LoweredAssertionKind.nonWordBoundaryUnicodeIgnoreCase
                : LoweredAssertionKind.nonWordBoundaryAscii,
        };
        return LoweredAssertion(loweredKind);

      case LookaheadNode(:final body):
        return LoweredLookahead(lower(body));
    }
  }

  return lower(ast);
}

// ---------------------------------------------------------------------------
// Sweep-Line Equivalence Class Partitioning (`partitionAlphabet`)
// ---------------------------------------------------------------------------

const int _flagLineTerminator = 1 << 0;
const int _flagAsciiWord = 1 << 1;
const int _flagUnicodeIgnoreCaseWord = 1 << 2;
const int _flagLeadSurrogate = 1 << 3;
const int _flagTrailSurrogate = 1 << 4;

/// Partition of UTF-16 `[0, 65536)` into contiguous equivalence classes
/// `1..classCount - 1`, with reserved [eofClass] at `0`.
@immutable
final class AlphabetPartition {
  AlphabetPartition._({
    required this.classCount,
    required this.ranges,
    required this.hasLineTerminatorClasses,
    required this.hasAsciiWordClasses,
    required this.hasUnicodeIgnoreCaseWordClasses,
    required this.hasLeadSurrogateClasses,
    required this.hasTrailSurrogateClasses,
    required Uint8List classFlags,
    required Int32List asciiClasses,
    required List<List<UnitRange>> rangesByClass,
  }) : _classFlags = classFlags,
       _asciiClasses = asciiClasses,
       _rangesByClass = rangesByClass;

  /// Reserved equivalence class ID representing end-of-input (`0`).
  static const int eofClass = 0;

  /// Total number of equivalence classes including [eofClass] (`>= 2`).
  final int classCount;

  /// Contiguous sorted UTF-16 ranges partitioning `[0, 0x10000)`.
  ///
  /// Adjacent entries always have distinct `classId`s, and every class ID in
  /// `1..classCount - 1` appears at least once.
  final List<IrAlphabetRange> ranges;

  /// Whether line-terminator boundaries were included in the partition.
  final bool hasLineTerminatorClasses;

  /// Whether ASCII `\w` boundaries were included in the partition.
  final bool hasAsciiWordClasses;

  /// Whether `/iu` `\w` (`[0-9A-Z_a-z] ∪ {U+017F, U+212A}`) boundaries were
  /// included in the partition.
  final bool hasUnicodeIgnoreCaseWordClasses;

  /// Whether lead-surrogate `[0xD800, 0xDC00)` boundaries were included.
  final bool hasLeadSurrogateClasses;

  /// Whether trail-surrogate `[0xDC00, 0xE000)` boundaries were included.
  final bool hasTrailSurrogateClasses;

  final Uint8List _classFlags;
  final Int32List _asciiClasses;
  final List<List<UnitRange>> _rangesByClass;

  /// Returns `true` if [classId] is a line-terminator class (`false` for `0`
  /// or when [hasLineTerminatorClasses] is `false`).
  bool isLineTerminatorClass(int classId) {
    RangeError.checkValueInInterval(classId, 0, classCount - 1, 'classId');
    return (_classFlags[classId] & _flagLineTerminator) != 0;
  }

  /// Returns `true` if [classId] is an ASCII word class (`false` for `0` or
  /// when [hasAsciiWordClasses] is `false`).
  bool isAsciiWordClass(int classId) {
    RangeError.checkValueInInterval(classId, 0, classCount - 1, 'classId');
    return (_classFlags[classId] & _flagAsciiWord) != 0;
  }

  /// Returns `true` if [classId] is an ECMA-262 `/iu` word class (`false` for
  /// `0` or when [hasUnicodeIgnoreCaseWordClasses] is `false`).
  bool isUnicodeIgnoreCaseWordClass(int classId) {
    RangeError.checkValueInInterval(classId, 0, classCount - 1, 'classId');
    return (_classFlags[classId] & _flagUnicodeIgnoreCaseWord) != 0;
  }

  /// Returns `true` if [classId] is a lead-surrogate class (`false` for `0` or
  /// when [hasLeadSurrogateClasses] is `false`).
  bool isLeadSurrogateClass(int classId) {
    RangeError.checkValueInInterval(classId, 0, classCount - 1, 'classId');
    return (_classFlags[classId] & _flagLeadSurrogate) != 0;
  }

  /// Returns `true` if [classId] is a trail-surrogate class (`false` for `0` or
  /// when [hasTrailSurrogateClasses] is `false`).
  bool isTrailSurrogateClass(int classId) {
    RangeError.checkValueInInterval(classId, 0, classCount - 1, 'classId');
    return (_classFlags[classId] & _flagTrailSurrogate) != 0;
  }

  /// Returns the equivalence class ID (`1..classCount - 1`) for UTF-16
  /// [codeUnit] (`0..0xFFFF`).
  int classOf(int codeUnit) {
    RangeError.checkValueInInterval(codeUnit, 0, 0xFFFF, 'codeUnit');
    if (codeUnit < 128) {
      return _asciiClasses[codeUnit];
    }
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
      'AlphabetPartition does not cover code unit 0x${codeUnit.toRadixString(16)}',
    );
  }

  /// Returns the sorted, deduplicated equivalence class IDs (`1..classCount-1`)
  /// whose union equals [unitRanges].
  ///
  /// Throws [ArgumentError] if any partition range straddles a boundary of
  /// [unitRanges] (indicating [unitRanges] was not included in partitioning).
  List<int> classesForRanges(List<UnitRange> unitRanges) {
    if (unitRanges.isEmpty) {
      return const <int>[];
    }
    final norm = _isNormalizedUnitRanges(unitRanges)
        ? unitRanges
        : normalizeUnitRanges(unitRanges);
    final seen = <int>{};
    for (final u in norm) {
      var idx = _findRangeIndex(u.start);
      if (ranges[idx].start != u.start) {
        throw ArgumentError(
          'Range $u straddles partition boundary ${ranges[idx]}',
        );
      }
      while (idx < ranges.length && ranges[idx].start < u.end) {
        final r = ranges[idx];
        if (r.end > u.end) {
          throw ArgumentError(
            'Range $u straddles partition boundary $r',
          );
        }
        seen.add(r.classId);
        idx++;
      }
    }
    final result = seen.toList(growable: false)..sort();
    return result;
  }

  int _findRangeIndex(int codeUnit) {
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
        return mid;
      }
    }
    throw StateError(
      'AlphabetPartition does not cover code unit 0x${codeUnit.toRadixString(16)}',
    );
  }

  /// Returns the unmodifiable list of UTF-16 [UnitRange]s belonging to
  /// [classId] (empty for [eofClass] `0`).
  List<UnitRange> rangesForClass(int classId) {
    RangeError.checkValueInInterval(classId, 0, classCount - 1, 'classId');
    return _rangesByClass[classId];
  }

  /// Returns a deterministic representative UTF-16 code unit for [classId]
  /// (`1..classCount - 1`).
  ///
  /// Throws [RangeError] if [classId] is `0` or out of bounds.
  int representativeCodeUnit(int classId) {
    RangeError.checkValueInInterval(classId, 1, classCount - 1, 'classId');
    return _rangesByClass[classId].first.start;
  }

  /// Converts this partition into a canonical [IrAlphabet] satisfying all
  /// `ScannerIr.validate()` alphabet invariants.
  IrAlphabet toIrAlphabet() => IrAlphabet(
    classCount: classCount,
    eofClass: eofClass,
    ranges: ranges,
  );
}

/// Computes the exact minimal UTF-16 equivalence-class partition for [rules]
/// using collision-free complement-flipped incremental partition refinement.
///
/// Assertion boundaries (`LineTerminator`, ASCII `\w`, `/iu` `\w`, lead/trail
/// surrogates) are included ONLY when the corresponding [LoweredAssertionKind]
/// appears in [rules], keeping `classCount` minimal for assertion-free
/// scanners.
AlphabetPartition partitionAlphabet(
  List<LoweredNode> rules, {
  required bool unicode,
}) {
  final uniqueRangeSets = <UnitRangeSet>{};
  var hasLineTerm = false;
  var hasAsciiWord = false;
  var hasUnicodeIgnoreCaseWord = false;
  var hasLeadSurr = false;
  var hasTrailSurr = false;

  // Iterative traversal over all lowered rule ASTs.
  final stack = <LoweredNode>[...rules];
  while (stack.isNotEmpty) {
    final node = stack.removeLast();
    switch (node) {
      case LoweredEmpty() || LoweredNever():
        break;
      case LoweredUnitRange(:final ranges):
        uniqueRangeSets.add(UnitRangeSet._normalized(ranges));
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
      case LoweredCapture(:final body):
        stack.add(body);
      case LoweredLookahead(:final body):
        stack.add(body);
      case LoweredAssertion(:final kind):
        switch (kind) {
          case LoweredAssertionKind.startOfInput:
          case LoweredAssertionKind.endOfInput:
            break;
          case LoweredAssertionKind.startOfLine:
          case LoweredAssertionKind.endOfLine:
            hasLineTerm = true;
          case LoweredAssertionKind.wordBoundaryAscii:
          case LoweredAssertionKind.nonWordBoundaryAscii:
            hasAsciiWord = true;
          case LoweredAssertionKind.wordBoundaryUnicodeIgnoreCase:
          case LoweredAssertionKind.nonWordBoundaryUnicodeIgnoreCase:
            hasUnicodeIgnoreCaseWord = true;
          case LoweredAssertionKind.notAfterLeadSurrogate:
            hasLeadSurr = true;
          case LoweredAssertionKind.notTrailSurrogate:
            hasTrailSurr = true;
        }
    }
  }

  if (!unicode && (hasUnicodeIgnoreCaseWord || hasLeadSurr || hasTrailSurr)) {
    throw const ScannerCompileException(
      'Unicode-only assertions cannot be partitioned when unicode is false',
    );
  }

  // Build combined refinement set list (rule character sets + active assertion
  // predicates).
  if (hasLineTerm) {
    uniqueRangeSets.add(_lineTerminatorUnitSet);
  }
  if (hasAsciiWord) {
    uniqueRangeSets.add(_asciiWordUnitSet);
  }
  if (hasUnicodeIgnoreCaseWord) {
    uniqueRangeSets.add(_unicodeIgnoreCaseWordUnitSet);
  }
  if (hasLeadSurr) {
    uniqueRangeSets.add(_leadSurrogateUnitSet);
  }
  if (hasTrailSurr) {
    uniqueRangeSets.add(_trailSurrogateUnitSet);
  }

  // Collect, sort, and deduplicate elementary boundary points in [0, 0x10000].
  final rawBoundaries = <int>[0, maxBmpCodeUnit];
  for (final set in uniqueRangeSets) {
    for (final r in set.ranges) {
      rawBoundaries.add(r.start);
      rawBoundaries.add(r.end);
    }
  }
  rawBoundaries.sort();

  final boundaries = <int>[rawBoundaries[0]];
  for (var i = 1; i < rawBoundaries.length; i++) {
    final b = rawBoundaries[i];
    if (b != boundaries.last) {
      boundaries.add(b);
    }
  }

  final m = boundaries.length - 1; // Always >= 1 (0 and 0x10000).

  // Exact collision-free incremental partition refinement over elementary
  // intervals [boundaries[j], boundaries[j + 1]) for j in 0..m-1.
  final classOfInterval = Int32List(m);
  final classSize = Int32List(m);
  classSize[0] = m;
  var numClasses = 1;

  final hitCount = Int32List(m);
  final splitTarget = Int32List(m)..fillRange(0, m, -1);
  final touched = <int>[];
  final marked = <int>[];
  final complement = <int>[];

  for (final set in uniqueRangeSets) {
    if (numClasses == m) {
      // Every elementary interval already occupies its own singleton class.
      break;
    }
    marked.clear();
    var idx = 0;
    for (final r in set.ranges) {
      // Advance idx to boundaries[idx] == r.start (binary search when far).
      if (boundaries[idx] < r.start) {
        var lo = idx;
        var hi = m;
        while (lo < hi) {
          final mid = (lo + hi) >>> 1;
          if (boundaries[mid] < r.start) {
            lo = mid + 1;
          } else {
            hi = mid;
          }
        }
        idx = lo;
      }
      while (idx < m && boundaries[idx] < r.end) {
        marked.add(idx);
        idx++;
      }
    }

    if (marked.isEmpty || marked.length == m) {
      continue;
    }

    // Complement-flip optimization: splitting by S or by ~S yields the exact
    // same partition, so always iterate the smaller half (<= m / 2).
    final List<int> active;
    if (marked.length > (m >> 1)) {
      complement.clear();
      var mk = 0;
      for (var j = 0; j < m; j++) {
        if (mk < marked.length && marked[mk] == j) {
          mk++;
        } else {
          complement.add(j);
        }
      }
      active = complement;
    } else {
      active = marked;
    }

    // Pass 1: Count hits per existing class.
    for (var i = 0; i < active.length; i++) {
      final c = classOfInterval[active[i]];
      if (hitCount[c]++ == 0) {
        touched.add(c);
      }
    }

    // Allocate new classes for every strictly split existing class.
    for (var i = 0; i < touched.length; i++) {
      final c = touched[i];
      final hits = hitCount[c];
      if (hits < classSize[c]) {
        final newClass = numClasses++;
        splitTarget[c] = newClass;
        classSize[newClass] = hits;
        classSize[c] -= hits;
      }
    }

    // Pass 2: Reassign active intervals belonging to split classes.
    for (var i = 0; i < active.length; i++) {
      final j = active[i];
      final target = splitTarget[classOfInterval[j]];
      if (target >= 0) {
        classOfInterval[j] = target;
      }
    }

    // Reset scratch buffers.
    for (var i = 0; i < touched.length; i++) {
      final c = touched[i];
      hitCount[c] = 0;
      splitTarget[c] = -1;
    }
    touched.clear();
  }

  // Canonical left-to-right first-appearance numbering `1..K-1` + coalescing.
  final remap = Int32List(numClasses);
  var nextClassId = 1;
  final irRanges = <IrAlphabetRange>[];
  final firstUnit = <int>[0]; // Index 0 unused (eofClass).

  for (var j = 0; j < m; j++) {
    final raw = classOfInterval[j];
    var cid = remap[raw];
    if (cid == 0) {
      cid = nextClassId++;
      remap[raw] = cid;
      firstUnit.add(boundaries[j]);
    }
    final start = boundaries[j];
    final end = boundaries[j + 1];
    if (irRanges.isNotEmpty && irRanges.last.classId == cid) {
      final prev = irRanges.removeLast();
      irRanges.add(IrAlphabetRange(start: prev.start, end: end, classId: cid));
    } else {
      irRanges.add(IrAlphabetRange(start: start, end: end, classId: cid));
    }
  }

  final classCount = nextClassId;

  // Populate per-class assertion property bitflags (class 0 remains 0).
  final classFlags = Uint8List(classCount);
  for (var cid = 1; cid < classCount; cid++) {
    final u = firstUnit[cid];
    var flags = 0;
    if (hasLineTerm && _isLineTerminatorUnit(u)) {
      flags |= _flagLineTerminator;
    }
    if (hasAsciiWord && _isAsciiWordUnit(u)) {
      flags |= _flagAsciiWord;
    }
    if (hasUnicodeIgnoreCaseWord && _isUnicodeIgnoreCaseWordUnit(u)) {
      flags |= _flagUnicodeIgnoreCaseWord;
    }
    if (hasLeadSurr && _isLeadSurrogateUnit(u)) {
      flags |= _flagLeadSurrogate;
    }
    if (hasTrailSurr && _isTrailSurrogateUnit(u)) {
      flags |= _flagTrailSurrogate;
    }
    classFlags[cid] = flags;
  }

  // Populate 128-entry ASCII lookup table and per-class UnitRange lists.
  final asciiClasses = Int32List(128);
  final perClassBuckets = List<List<UnitRange>>.generate(
    classCount,
    (_) => <UnitRange>[],
  );
  for (final r in irRanges) {
    perClassBuckets[r.classId].add(UnitRange(r.start, r.end));
    if (r.start < 128) {
      final limit = r.end < 128 ? r.end : 128;
      for (var cu = r.start; cu < limit; cu++) {
        asciiClasses[cu] = r.classId;
      }
    }
  }

  final rangesByClass = List<List<UnitRange>>.unmodifiable(<List<UnitRange>>[
    for (final bucket in perClassBuckets) List<UnitRange>.unmodifiable(bucket),
  ]);

  return AlphabetPartition._(
    classCount: classCount,
    ranges: List<IrAlphabetRange>.unmodifiable(irRanges),
    hasLineTerminatorClasses: hasLineTerm,
    hasAsciiWordClasses: hasAsciiWord,
    hasUnicodeIgnoreCaseWordClasses: hasUnicodeIgnoreCaseWord,
    hasLeadSurrogateClasses: hasLeadSurr,
    hasTrailSurrogateClasses: hasTrailSurr,
    classFlags: classFlags,
    asciiClasses: asciiClasses,
    rangesByClass: rangesByClass,
  );
}

bool _unitRangeListEquals(List<UnitRange> a, List<UnitRange> b) {
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) return false;
  }
  return true;
}

bool _nodeListEquals(List<LoweredNode> a, List<LoweredNode> b) {
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) return false;
  }
  return true;
}
