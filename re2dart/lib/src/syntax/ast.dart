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

/// Exclusive upper bound of the Unicode code-point universe `[0, 0x110000)`.
const int maxUnicodeCodePoint = 0x110000;

/// Exclusive upper bound of the 16-bit UTF-16 code-unit universe `[0, 0x10000)`.
const int maxBmpCodeUnit = 0x10000;

/// A non-empty half-open code-point interval `[start, end)`.
///
/// Always satisfies `0 <= start < end <= 0x110000`.
@immutable
final class CodePointRange implements Comparable<CodePointRange> {
  /// Creates a half-open range `[start, end)`.
  const CodePointRange(this.start, this.end)
    : assert(start >= 0, 'start must be non-negative'),
      assert(start < end, 'start must be strictly less than end'),
      assert(
        end <= maxUnicodeCodePoint,
        'end must not exceed 0x110000',
      );

  /// Creates a single-code-point range `[codePoint, codePoint + 1)`.
  const CodePointRange.single(int codePoint) : this(codePoint, codePoint + 1);

  /// Deserializes a [CodePointRange] from JSON.
  factory CodePointRange.fromJson(Map<String, Object?> json) {
    final start = _readInt(json, 'start');
    final end = _readInt(json, 'end');
    if (start < 0 || start >= end || end > maxUnicodeCodePoint) {
      throw FormatException(
        'Invalid CodePointRange [$start, $end): '
        'expected 0 <= start < end <= 0x110000',
      );
    }
    return CodePointRange(start, end);
  }

  /// Inclusive lower bound (`0 <= start < end`).
  final int start;

  /// Exclusive upper bound (`start < end <= 0x110000`).
  final int end;

  /// Number of code points in `[start, end)`.
  int get length => end - start;

  /// Returns `true` if [codePoint] lies within `[start, end)`.
  bool contains(int codePoint) => codePoint >= start && codePoint < end;

  /// Serializes this range to JSON (`{"start": start, "end": end}`).
  Map<String, Object?> toJson() => <String, Object?>{
    'start': start,
    'end': end,
  };

  @override
  int compareTo(CodePointRange other) {
    final cmp = start.compareTo(other.start);
    return cmp != 0 ? cmp : end.compareTo(other.end);
  }

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is CodePointRange && start == other.start && end == other.end;

  @override
  int get hashCode => Object.hash(start, end);

  @override
  String toString() =>
      'CodePointRange(0x${start.toRadixString(16)}, '
      '0x${end.toRadixString(16)})';
}

/// Returns `true` if [ranges] is already sorted, disjoint, and non-adjacent.
bool _isNormalized(List<CodePointRange> ranges) {
  for (var i = 1; i < ranges.length; i++) {
    if (ranges[i - 1].end >= ranges[i].start) {
      return false;
    }
  }
  return true;
}

/// Returns a sorted, strictly disjoint, coalesced list of [CodePointRange]s.
///
/// Touching intervals such as `[0, 5)` and `[5, 10)` are merged into `[0, 10)`.
List<CodePointRange> normalizeRanges(Iterable<CodePointRange> ranges) {
  if (ranges is List<CodePointRange>) {
    if (ranges.isEmpty) {
      return <CodePointRange>[];
    }
    if (_isNormalized(ranges)) {
      return List<CodePointRange>.of(ranges);
    }
  }
  final sorted = List<CodePointRange>.of(ranges);
  if (sorted.isEmpty) {
    return sorted;
  }
  sorted.sort();
  final result = <CodePointRange>[];
  var curStart = sorted[0].start;
  var curEnd = sorted[0].end;
  for (var i = 1; i < sorted.length; i++) {
    final r = sorted[i];
    if (r.start <= curEnd) {
      if (r.end > curEnd) {
        curEnd = r.end;
      }
    } else {
      result.add(CodePointRange(curStart, curEnd));
      curStart = r.start;
      curEnd = r.end;
    }
  }
  result.add(CodePointRange(curStart, curEnd));
  return result;
}

/// Computes the sorted, disjoint, coalesced union `a ∪ b`.
List<CodePointRange> unionRanges(
  List<CodePointRange> a,
  List<CodePointRange> b,
) {
  final na = _isNormalized(a) ? a : normalizeRanges(a);
  final nb = _isNormalized(b) ? b : normalizeRanges(b);
  if (na.isEmpty) {
    return List<CodePointRange>.of(nb);
  }
  if (nb.isEmpty) {
    return List<CodePointRange>.of(na);
  }

  final result = <CodePointRange>[];
  void append(CodePointRange r) {
    if (result.isNotEmpty && r.start <= result.last.end) {
      if (r.end > result.last.end) {
        result[result.length - 1] = CodePointRange(result.last.start, r.end);
      }
    } else {
      result.add(r);
    }
  }

  var i = 0;
  var j = 0;
  while (i < na.length && j < nb.length) {
    if (na[i].start <= nb[j].start) {
      append(na[i++]);
    } else {
      append(nb[j++]);
    }
  }
  while (i < na.length) {
    append(na[i++]);
  }
  while (j < nb.length) {
    append(nb[j++]);
  }
  return result;
}

/// Computes the sorted, disjoint, coalesced intersection `a ∩ b`.
List<CodePointRange> intersectRanges(
  List<CodePointRange> a,
  List<CodePointRange> b,
) {
  final na = _isNormalized(a) ? a : normalizeRanges(a);
  final nb = _isNormalized(b) ? b : normalizeRanges(b);
  if (na.isEmpty || nb.isEmpty) {
    return <CodePointRange>[];
  }

  final result = <CodePointRange>[];
  var i = 0;
  var j = 0;
  while (i < na.length && j < nb.length) {
    final ra = na[i];
    final rb = nb[j];
    final lo = ra.start > rb.start ? ra.start : rb.start;
    final hi = ra.end < rb.end ? ra.end : rb.end;
    if (lo < hi) {
      result.add(CodePointRange(lo, hi));
    }
    if (ra.end < rb.end) {
      i++;
    } else if (rb.end < ra.end) {
      j++;
    } else {
      i++;
      j++;
    }
  }
  return result;
}

/// Computes the complement `[0, maxCodePoint) \ ranges`.
///
/// Ranges extending past [maxCodePoint] are clipped to [maxCodePoint].
List<CodePointRange> complementRanges(
  List<CodePointRange> ranges, {
  int maxCodePoint = maxUnicodeCodePoint,
}) {
  RangeError.checkValueInInterval(
    maxCodePoint,
    1,
    maxUnicodeCodePoint,
    'maxCodePoint',
  );
  final norm = _isNormalized(ranges) ? ranges : normalizeRanges(ranges);
  final result = <CodePointRange>[];
  var cursor = 0;
  for (var i = 0; i < norm.length; i++) {
    final r = norm[i];
    if (r.start >= maxCodePoint) {
      break;
    }
    if (r.start > cursor) {
      result.add(CodePointRange(cursor, r.start));
    }
    cursor = r.end < maxCodePoint ? r.end : maxCodePoint;
    if (cursor >= maxCodePoint) {
      break;
    }
  }
  if (cursor < maxCodePoint) {
    result.add(CodePointRange(cursor, maxCodePoint));
  }
  return result;
}

/// Computes the set difference `a \ b` as a sorted, disjoint, coalesced list.
List<CodePointRange> subtractRanges(
  List<CodePointRange> a,
  List<CodePointRange> b,
) {
  final na = _isNormalized(a) ? a : normalizeRanges(a);
  if (na.isEmpty) {
    return <CodePointRange>[];
  }
  final nb = _isNormalized(b) ? b : normalizeRanges(b);
  if (nb.isEmpty) {
    return List<CodePointRange>.of(na);
  }

  final result = <CodePointRange>[];
  var j = 0;
  for (var i = 0; i < na.length; i++) {
    final ra = na[i];
    var cur = ra.start;
    while (j < nb.length && nb[j].end <= cur) {
      j++;
    }
    while (j < nb.length && nb[j].start < ra.end) {
      final rb = nb[j];
      if (rb.start > cur) {
        result.add(CodePointRange(cur, rb.start));
      }
      if (rb.end >= ra.end) {
        cur = ra.end;
        // Keep j pointing at rb because rb may overlap subsequent ranges in na.
        break;
      }
      cur = rb.end;
      j++;
    }
    if (cur < ra.end) {
      result.add(CodePointRange(cur, ra.end));
    }
  }
  return result;
}

/// Binary-search membership check on a normalized [CodePointRange] list.
bool rangesContain(List<CodePointRange> normalizedRanges, int codePoint) {
  var lo = 0;
  var hi = normalizedRanges.length - 1;
  while (lo <= hi) {
    final mid = (lo + hi) >>> 1;
    final r = normalizedRanges[mid];
    if (codePoint < r.start) {
      hi = mid - 1;
    } else if (codePoint >= r.end) {
      lo = mid + 1;
    } else {
      return true;
    }
  }
  return false;
}

/// Shorthand character class escapes (`\d`, `\D`, `\s`, `\S`, `\w`, `\W`).
enum ShorthandClass {
  digit,
  nonDigit,
  whitespace,
  nonWhitespace,
  word,
  nonWord,
}

/// Zero-width assertion kinds supported in the regular subset.
enum AssertionKind {
  startOfInput,
  startOfLine,
  endOfInput,
  endOfLine,
  wordBoundary,
  nonWordBoundary,
}

/// An element inside a bracketed [CharClassNode].
@immutable
sealed class CharClassItem {
  const CharClassItem({this.spanStart = 0, this.spanEnd = 0})
    : assert(spanStart >= 0, 'spanStart must be non-negative'),
      assert(spanEnd >= spanStart, 'spanEnd must be >= spanStart');

  /// Deserializes a [CharClassItem] from JSON.
  factory CharClassItem.fromJson(Map<String, Object?> json) {
    final type = _readString(json, 'type');
    final spanStart = _readOptionalInt(json, 'spanStart') ?? 0;
    final spanEnd = _readOptionalInt(json, 'spanEnd') ?? 0;
    _validateSpan(spanStart, spanEnd, 'CharClassItem');
    return switch (type) {
      'literal' => _parseCharClassLiteral(json, spanStart, spanEnd),
      'range' => _parseCharClassRange(json, spanStart, spanEnd),
      'shorthand' => CharClassShorthand(
        _parseEnum(ShorthandClass.values, _readString(json, 'kind'), 'kind'),
        spanStart: spanStart,
        spanEnd: spanEnd,
      ),
      'unicodeProperty' => CharClassUnicodeProperty(
        _readString(json, 'name'),
        _readNullableString(json, 'value'),
        negated: _readBool(json, 'negated'),
        spanStart: spanStart,
        spanEnd: spanEnd,
      ),
      _ => throw FormatException('Unknown CharClassItem type "$type"'),
    };
  }

  /// Inclusive UTF-16 start offset in the source pattern.
  final int spanStart;

  /// Exclusive UTF-16 end offset in the source pattern.
  final int spanEnd;

  /// Serializes this item to JSON.
  Map<String, Object?> toJson();

  /// Returns `true` if this item has the same structure as [other], ignoring
  /// [spanStart] and [spanEnd].
  bool structurallyEquals(CharClassItem other);
}

/// A single literal code point inside a character class.
@immutable
final class CharClassLiteral extends CharClassItem {
  /// Creates a literal character-class item for [codePoint].
  const CharClassLiteral(
    this.codePoint, {
    super.spanStart = 0,
    super.spanEnd = 0,
  }) : assert(
         codePoint >= 0 && codePoint < maxUnicodeCodePoint,
         'codePoint must be in [0, 0x10FFFF]',
       );

  /// The literal code point (`0..0x10FFFF`).
  final int codePoint;

  @override
  Map<String, Object?> toJson() => <String, Object?>{
    'type': 'literal',
    'codePoint': codePoint,
    'spanStart': spanStart,
    'spanEnd': spanEnd,
  };

  @override
  bool structurallyEquals(CharClassItem other) =>
      other is CharClassLiteral && codePoint == other.codePoint;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is CharClassLiteral &&
          codePoint == other.codePoint &&
          spanStart == other.spanStart &&
          spanEnd == other.spanEnd;

  @override
  int get hashCode =>
      Object.hash(CharClassLiteral, codePoint, spanStart, spanEnd);

  @override
  String toString() => 'CharClassLiteral(0x${codePoint.toRadixString(16)})';
}

/// An inclusive code-point range `[from..to]` inside a character class (`[a-z]`).
///
/// Unlike [CodePointRange] (which is half-open `[start, end)`), both [from] and
/// [to] are **inclusive** (`0 <= from <= to <= 0x10FFFF`). Use
/// [toCodePointRange] to convert to a half-open [CodePointRange].
@immutable
final class CharClassRange extends CharClassItem {
  /// Creates an inclusive character-class range `[from..to]`.
  const CharClassRange(
    this.from,
    this.to, {
    super.spanStart = 0,
    super.spanEnd = 0,
  }) : assert(from >= 0, 'from must be non-negative'),
       assert(from <= to, 'from must be <= to'),
       assert(to < maxUnicodeCodePoint, 'to must be <= 0x10FFFF');

  /// Inclusive start code point (`0 <= from <= to`).
  final int from;

  /// Inclusive end code point (`from <= to <= 0x10FFFF`).
  final int to;

  /// Converts this inclusive range to a half-open [CodePointRange].
  CodePointRange toCodePointRange() => CodePointRange(from, to + 1);

  @override
  Map<String, Object?> toJson() => <String, Object?>{
    'type': 'range',
    'from': from,
    'to': to,
    'spanStart': spanStart,
    'spanEnd': spanEnd,
  };

  @override
  bool structurallyEquals(CharClassItem other) =>
      other is CharClassRange && from == other.from && to == other.to;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is CharClassRange &&
          from == other.from &&
          to == other.to &&
          spanStart == other.spanStart &&
          spanEnd == other.spanEnd;

  @override
  int get hashCode => Object.hash(CharClassRange, from, to, spanStart, spanEnd);

  @override
  String toString() =>
      'CharClassRange(0x${from.toRadixString(16)}..0x${to.toRadixString(16)})';
}

/// A shorthand character class (`\d`, `\D`, `\s`, `\S`, `\w`, `\W`).
@immutable
final class CharClassShorthand extends CharClassItem {
  /// Creates a shorthand character-class item.
  const CharClassShorthand(
    this.kind, {
    super.spanStart = 0,
    super.spanEnd = 0,
  });

  /// Which shorthand class this item represents.
  final ShorthandClass kind;

  @override
  Map<String, Object?> toJson() => <String, Object?>{
    'type': 'shorthand',
    'kind': kind.name,
    'spanStart': spanStart,
    'spanEnd': spanEnd,
  };

  @override
  bool structurallyEquals(CharClassItem other) =>
      other is CharClassShorthand && kind == other.kind;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is CharClassShorthand &&
          kind == other.kind &&
          spanStart == other.spanStart &&
          spanEnd == other.spanEnd;

  @override
  int get hashCode => Object.hash(CharClassShorthand, kind, spanStart, spanEnd);

  @override
  String toString() => 'CharClassShorthand(${kind.name})';
}

/// A Unicode property escape (`\p{...}` or `\P{...}`).
@immutable
final class CharClassUnicodeProperty extends CharClassItem {
  /// Creates a Unicode property item (`\p{name}` / `\p{name=value}`).
  const CharClassUnicodeProperty(
    this.name,
    this.value, {
    required this.negated,
    super.spanStart = 0,
    super.spanEnd = 0,
  });

  /// Property name (e.g. `'L'`, `'General_Category'`, `'Script'`, `'ASCII'`).
  final String name;

  /// Optional property value (e.g. `'Latin'` in `\p{Script=Latin}`).
  final String? value;

  /// `true` for `\P{...}`, `false` for `\p{...}`.
  final bool negated;

  @override
  Map<String, Object?> toJson() => <String, Object?>{
    'type': 'unicodeProperty',
    'name': name,
    'value': value,
    'negated': negated,
    'spanStart': spanStart,
    'spanEnd': spanEnd,
  };

  @override
  bool structurallyEquals(CharClassItem other) =>
      other is CharClassUnicodeProperty &&
      name == other.name &&
      value == other.value &&
      negated == other.negated;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is CharClassUnicodeProperty &&
          name == other.name &&
          value == other.value &&
          negated == other.negated &&
          spanStart == other.spanStart &&
          spanEnd == other.spanEnd;

  @override
  int get hashCode => Object.hash(
    CharClassUnicodeProperty,
    name,
    value,
    negated,
    spanStart,
    spanEnd,
  );

  @override
  String toString() {
    final prefix = negated ? r'\P' : r'\p';
    return value == null ? '$prefix{$name}' : '$prefix{$name=$value}';
  }
}

/// Base sealed class for the parsed regular-subset [RegExp] AST.
@immutable
sealed class RegexNode {
  const RegexNode({this.spanStart = 0, this.spanEnd = 0})
    : assert(spanStart >= 0, 'spanStart must be non-negative'),
      assert(spanEnd >= spanStart, 'spanEnd must be >= spanStart');

  /// Deserializes a [RegexNode] from JSON.
  factory RegexNode.fromJson(Map<String, Object?> json) {
    final type = _readString(json, 'type');
    final spanStart = _readOptionalInt(json, 'spanStart') ?? 0;
    final spanEnd = _readOptionalInt(json, 'spanEnd') ?? 0;
    _validateSpan(spanStart, spanEnd, 'RegexNode');
    return switch (type) {
      'empty' => EmptyNode(spanStart: spanStart, spanEnd: spanEnd),
      'literal' => _parseLiteralNode(json, spanStart, spanEnd),
      'charClass' => CharClassNode(
        [
          for (final item in _readList(json, 'items'))
            CharClassItem.fromJson(_expectMap(item, 'items[]')),
        ],
        negated: _readBool(json, 'negated'),
        spanStart: spanStart,
        spanEnd: spanEnd,
      ),
      'dot' => DotNode(spanStart: spanStart, spanEnd: spanEnd),
      'sequence' => SequenceNode(
        [
          for (final child in _readList(json, 'children'))
            RegexNode.fromJson(_expectMap(child, 'children[]')),
        ],
        spanStart: spanStart,
        spanEnd: spanEnd,
      ),
      'alternation' => AlternationNode(
        [
          for (final alt in _readList(json, 'alternatives'))
            RegexNode.fromJson(_expectMap(alt, 'alternatives[]')),
        ],
        spanStart: spanStart,
        spanEnd: spanEnd,
      ),
      'quantifier' => _parseQuantifierNode(json, spanStart, spanEnd),
      'capture' => _parseCaptureNode(json, spanStart, spanEnd),
      'assertion' => AssertionNode(
        _parseEnum(AssertionKind.values, _readString(json, 'kind'), 'kind'),
        spanStart: spanStart,
        spanEnd: spanEnd,
      ),
      'lookahead' => LookaheadNode(
        RegexNode.fromJson(_readMap(json, 'body')),
        spanStart: spanStart,
        spanEnd: spanEnd,
      ),
      _ => throw FormatException('Unknown RegexNode type "$type"'),
    };
  }

  /// Inclusive UTF-16 start offset in the source pattern.
  final int spanStart;

  /// Exclusive UTF-16 end offset in the source pattern.
  final int spanEnd;

  /// Serializes this AST node to JSON.
  Map<String, Object?> toJson();

  /// Returns `true` if this AST matches [other] structurally, ignoring
  /// [spanStart] and [spanEnd].
  bool structurallyEquals(RegexNode other);
}

/// Empty expression (`ε`), matching zero code units.
@immutable
final class EmptyNode extends RegexNode {
  const EmptyNode({super.spanStart = 0, super.spanEnd = 0});

  @override
  Map<String, Object?> toJson() => <String, Object?>{
    'type': 'empty',
    'spanStart': spanStart,
    'spanEnd': spanEnd,
  };

  @override
  bool structurallyEquals(RegexNode other) => other is EmptyNode;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is EmptyNode &&
          spanStart == other.spanStart &&
          spanEnd == other.spanEnd;

  @override
  int get hashCode => Object.hash(EmptyNode, spanStart, spanEnd);

  @override
  String toString() => 'EmptyNode()';
}

/// A single literal code point (Unicode scalar or UTF-16 code unit).
@immutable
final class LiteralNode extends RegexNode {
  const LiteralNode(
    this.codePoint, {
    super.spanStart = 0,
    super.spanEnd = 0,
  }) : assert(
         codePoint >= 0 && codePoint < maxUnicodeCodePoint,
         'codePoint must be in [0, 0x10FFFF]',
       );

  /// The literal code point (`0..0x10FFFF`).
  final int codePoint;

  @override
  Map<String, Object?> toJson() => <String, Object?>{
    'type': 'literal',
    'codePoint': codePoint,
    'spanStart': spanStart,
    'spanEnd': spanEnd,
  };

  @override
  bool structurallyEquals(RegexNode other) =>
      other is LiteralNode && codePoint == other.codePoint;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is LiteralNode &&
          codePoint == other.codePoint &&
          spanStart == other.spanStart &&
          spanEnd == other.spanEnd;

  @override
  int get hashCode => Object.hash(LiteralNode, codePoint, spanStart, spanEnd);

  @override
  String toString() => 'LiteralNode(0x${codePoint.toRadixString(16)})';
}

/// A character class (`[...]`, `[^...]`, standalone shorthand, or `\p`/`\P`).
@immutable
final class CharClassNode extends RegexNode {
  CharClassNode(
    List<CharClassItem> items, {
    required this.negated,
    super.spanStart = 0,
    super.spanEnd = 0,
  }) : items = List<CharClassItem>.unmodifiable(items);

  /// Unmodifiable list of items in this character class (may be empty for `[]`
  /// or `[^]`).
  final List<CharClassItem> items;

  /// `true` for negated classes `[^...]`, `false` otherwise.
  final bool negated;

  @override
  Map<String, Object?> toJson() => <String, Object?>{
    'type': 'charClass',
    'negated': negated,
    'items': [for (final item in items) item.toJson()],
    'spanStart': spanStart,
    'spanEnd': spanEnd,
  };

  @override
  bool structurallyEquals(RegexNode other) =>
      other is CharClassNode &&
      negated == other.negated &&
      _listStructurallyEqualsItems(items, other.items);

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is CharClassNode &&
          negated == other.negated &&
          spanStart == other.spanStart &&
          spanEnd == other.spanEnd &&
          _listEquals(items, other.items);

  @override
  int get hashCode => Object.hash(
    CharClassNode,
    negated,
    Object.hashAll(items),
    spanStart,
    spanEnd,
  );

  @override
  String toString() => 'CharClassNode(negated: $negated, items: $items)';
}

/// Wildcard `.` matcher (subject to per-rule `dotAll` and scanner `unicode`).
@immutable
final class DotNode extends RegexNode {
  const DotNode({super.spanStart = 0, super.spanEnd = 0});

  @override
  Map<String, Object?> toJson() => <String, Object?>{
    'type': 'dot',
    'spanStart': spanStart,
    'spanEnd': spanEnd,
  };

  @override
  bool structurallyEquals(RegexNode other) => other is DotNode;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is DotNode &&
          spanStart == other.spanStart &&
          spanEnd == other.spanEnd;

  @override
  int get hashCode => Object.hash(DotNode, spanStart, spanEnd);

  @override
  String toString() => 'DotNode()';
}

/// Concatenation of zero or more child nodes.
@immutable
final class SequenceNode extends RegexNode {
  SequenceNode(
    List<RegexNode> children, {
    super.spanStart = 0,
    super.spanEnd = 0,
  }) : children = List<RegexNode>.unmodifiable(children);

  /// Unmodifiable ordered sequence of child nodes.
  final List<RegexNode> children;

  @override
  Map<String, Object?> toJson() => <String, Object?>{
    'type': 'sequence',
    'children': [for (final c in children) c.toJson()],
    'spanStart': spanStart,
    'spanEnd': spanEnd,
  };

  @override
  bool structurallyEquals(RegexNode other) =>
      other is SequenceNode &&
      _listStructurallyEqualsNodes(children, other.children);

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is SequenceNode &&
          spanStart == other.spanStart &&
          spanEnd == other.spanEnd &&
          _listEquals(children, other.children);

  @override
  int get hashCode => Object.hash(
    SequenceNode,
    Object.hashAll(children),
    spanStart,
    spanEnd,
  );

  @override
  String toString() => 'SequenceNode($children)';
}

/// Priority-ordered alternation `e1|e2|...`.
@immutable
final class AlternationNode extends RegexNode {
  AlternationNode(
    List<RegexNode> alternatives, {
    super.spanStart = 0,
    super.spanEnd = 0,
  }) : alternatives = List<RegexNode>.unmodifiable(alternatives);

  /// Unmodifiable ordered list of alternatives (left-to-right priority).
  final List<RegexNode> alternatives;

  @override
  Map<String, Object?> toJson() => <String, Object?>{
    'type': 'alternation',
    'alternatives': [for (final a in alternatives) a.toJson()],
    'spanStart': spanStart,
    'spanEnd': spanEnd,
  };

  @override
  bool structurallyEquals(RegexNode other) =>
      other is AlternationNode &&
      _listStructurallyEqualsNodes(alternatives, other.alternatives);

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is AlternationNode &&
          spanStart == other.spanStart &&
          spanEnd == other.spanEnd &&
          _listEquals(alternatives, other.alternatives);

  @override
  int get hashCode => Object.hash(
    AlternationNode,
    Object.hashAll(alternatives),
    spanStart,
    spanEnd,
  );

  @override
  String toString() => 'AlternationNode($alternatives)';
}

/// Quantified repetition (`*`, `+`, `?`, `{m,n}`, greedy or reluctant).
@immutable
final class QuantifierNode extends RegexNode {
  const QuantifierNode(
    this.body, {
    required this.min,
    required this.max,
    required this.greedy,
    super.spanStart = 0,
    super.spanEnd = 0,
  }) : assert(min >= 0, 'min must be non-negative'),
       assert(max == null || max >= min, 'max must be null or >= min');

  /// Quantified sub-expression.
  final RegexNode body;

  /// Minimum mandatory repetitions (`>= 0`).
  final int min;

  /// Maximum repetitions (`null` for unbounded `*`, `+`, `{m,}`).
  final int? max;

  /// `true` for greedy quantifiers, `false` for reluctant (`*?`, `+?`, ...).
  final bool greedy;

  @override
  Map<String, Object?> toJson() => <String, Object?>{
    'type': 'quantifier',
    'body': body.toJson(),
    'min': min,
    'max': max,
    'greedy': greedy,
    'spanStart': spanStart,
    'spanEnd': spanEnd,
  };

  @override
  bool structurallyEquals(RegexNode other) =>
      other is QuantifierNode &&
      min == other.min &&
      max == other.max &&
      greedy == other.greedy &&
      body.structurallyEquals(other.body);

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is QuantifierNode &&
          body == other.body &&
          min == other.min &&
          max == other.max &&
          greedy == other.greedy &&
          spanStart == other.spanStart &&
          spanEnd == other.spanEnd;

  @override
  int get hashCode =>
      Object.hash(QuantifierNode, body, min, max, greedy, spanStart, spanEnd);

  @override
  String toString() =>
      'QuantifierNode($body, min: $min, max: $max, greedy: $greedy)';
}

/// Numbered `(...)` or named `(?<name>...)` capturing group.
@immutable
final class CaptureNode extends RegexNode {
  const CaptureNode({
    required this.index,
    required this.name,
    required this.body,
    super.spanStart = 0,
    super.spanEnd = 0,
  }) : assert(index >= 1, 'capture index is 1-based'),
       assert(
         name == null || name != '',
         'capture name must be null or non-empty',
       );

  /// 1-based capturing group index assigned in opening-parenthesis preorder.
  final int index;

  /// Optional capture group name (`null` for numbered captures).
  final String? name;

  /// Captured sub-expression.
  final RegexNode body;

  @override
  Map<String, Object?> toJson() => <String, Object?>{
    'type': 'capture',
    'index': index,
    'name': name,
    'body': body.toJson(),
    'spanStart': spanStart,
    'spanEnd': spanEnd,
  };

  @override
  bool structurallyEquals(RegexNode other) =>
      other is CaptureNode &&
      index == other.index &&
      name == other.name &&
      body.structurallyEquals(other.body);

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is CaptureNode &&
          index == other.index &&
          name == other.name &&
          body == other.body &&
          spanStart == other.spanStart &&
          spanEnd == other.spanEnd;

  @override
  int get hashCode =>
      Object.hash(CaptureNode, index, name, body, spanStart, spanEnd);

  @override
  String toString() => 'CaptureNode(index: $index, name: $name, body: $body)';
}

/// Zero-width assertion (`^`, `$`, `\b`, `\B`).
@immutable
final class AssertionNode extends RegexNode {
  const AssertionNode(
    this.kind, {
    super.spanStart = 0,
    super.spanEnd = 0,
  });

  /// Assertion kind.
  final AssertionKind kind;

  @override
  Map<String, Object?> toJson() => <String, Object?>{
    'type': 'assertion',
    'kind': kind.name,
    'spanStart': spanStart,
    'spanEnd': spanEnd,
  };

  @override
  bool structurallyEquals(RegexNode other) =>
      other is AssertionNode && kind == other.kind;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is AssertionNode &&
          kind == other.kind &&
          spanStart == other.spanStart &&
          spanEnd == other.spanEnd;

  @override
  int get hashCode => Object.hash(AssertionNode, kind, spanStart, spanEnd);

  @override
  String toString() => 'AssertionNode(${kind.name})';
}

/// Trailing positive lookahead `(?=r2)` at rule end.
@immutable
final class LookaheadNode extends RegexNode {
  const LookaheadNode(
    this.body, {
    super.spanStart = 0,
    super.spanEnd = 0,
  });

  /// Regular lookahead expression `r2`.
  final RegexNode body;

  @override
  Map<String, Object?> toJson() => <String, Object?>{
    'type': 'lookahead',
    'body': body.toJson(),
    'spanStart': spanStart,
    'spanEnd': spanEnd,
  };

  @override
  bool structurallyEquals(RegexNode other) =>
      other is LookaheadNode && body.structurallyEquals(other.body);

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is LookaheadNode &&
          body == other.body &&
          spanStart == other.spanStart &&
          spanEnd == other.spanEnd;

  @override
  int get hashCode => Object.hash(LookaheadNode, body, spanStart, spanEnd);

  @override
  String toString() => 'LookaheadNode($body)';
}

// --- Private JSON & equality helpers ---

void _validateSpan(int spanStart, int spanEnd, String label) {
  if (spanStart < 0 || spanEnd < spanStart) {
    throw FormatException(
      'Invalid $label span [$spanStart, $spanEnd): '
      'expected 0 <= spanStart <= spanEnd',
    );
  }
}

CharClassLiteral _parseCharClassLiteral(
  Map<String, Object?> json,
  int spanStart,
  int spanEnd,
) {
  final cp = _readInt(json, 'codePoint');
  if (cp < 0 || cp >= maxUnicodeCodePoint) {
    throw FormatException('Invalid CharClassLiteral codePoint: $cp');
  }
  return CharClassLiteral(cp, spanStart: spanStart, spanEnd: spanEnd);
}

CharClassRange _parseCharClassRange(
  Map<String, Object?> json,
  int spanStart,
  int spanEnd,
) {
  final from = _readInt(json, 'from');
  final to = _readInt(json, 'to');
  if (from < 0 || from > to || to >= maxUnicodeCodePoint) {
    throw FormatException('Invalid CharClassRange [$from..$to]');
  }
  return CharClassRange(from, to, spanStart: spanStart, spanEnd: spanEnd);
}

LiteralNode _parseLiteralNode(
  Map<String, Object?> json,
  int spanStart,
  int spanEnd,
) {
  final cp = _readInt(json, 'codePoint');
  if (cp < 0 || cp >= maxUnicodeCodePoint) {
    throw FormatException('Invalid LiteralNode codePoint: $cp');
  }
  return LiteralNode(cp, spanStart: spanStart, spanEnd: spanEnd);
}

QuantifierNode _parseQuantifierNode(
  Map<String, Object?> json,
  int spanStart,
  int spanEnd,
) {
  final min = _readInt(json, 'min');
  final max = _readNullableInt(json, 'max');
  if (min < 0 || (max != null && max < min)) {
    throw FormatException('Invalid QuantifierNode bounds: min=$min, max=$max');
  }
  return QuantifierNode(
    RegexNode.fromJson(_readMap(json, 'body')),
    min: min,
    max: max,
    greedy: _readBool(json, 'greedy'),
    spanStart: spanStart,
    spanEnd: spanEnd,
  );
}

CaptureNode _parseCaptureNode(
  Map<String, Object?> json,
  int spanStart,
  int spanEnd,
) {
  final index = _readInt(json, 'index');
  if (index < 1) {
    throw FormatException('Invalid CaptureNode index: $index (expected >= 1)');
  }
  final name = _readNullableString(json, 'name');
  if (name != null && name.isEmpty) {
    throw const FormatException('CaptureNode name must be null or non-empty');
  }
  return CaptureNode(
    index: index,
    name: name,
    body: RegexNode.fromJson(_readMap(json, 'body')),
    spanStart: spanStart,
    spanEnd: spanEnd,
  );
}

int _readInt(Map<String, Object?> json, String key) {
  final value = json[key];
  if (value is! int) {
    throw FormatException('Expected int for "$key", got ${value.runtimeType}');
  }
  return value;
}

int? _readOptionalInt(Map<String, Object?> json, String key) {
  if (!json.containsKey(key) || json[key] == null) {
    return null;
  }
  return _readInt(json, key);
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

List<Object?> _readList(Map<String, Object?> json, String key) {
  final value = json[key];
  if (value is! List<Object?>) {
    throw FormatException('Expected List for "$key", got ${value.runtimeType}');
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

T _parseEnum<T extends Enum>(List<T> values, String name, String field) {
  for (final v in values) {
    if (v.name == name) {
      return v;
    }
  }
  throw FormatException('Unknown $field value "$name"');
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

bool _listStructurallyEqualsNodes(List<RegexNode> a, List<RegexNode> b) {
  if (identical(a, b)) {
    return true;
  }
  if (a.length != b.length) {
    return false;
  }
  for (var i = 0; i < a.length; i++) {
    if (!a[i].structurallyEquals(b[i])) {
      return false;
    }
  }
  return true;
}

bool _listStructurallyEqualsItems(
  List<CharClassItem> a,
  List<CharClassItem> b,
) {
  if (identical(a, b)) {
    return true;
  }
  if (a.length != b.length) {
    return false;
  }
  for (var i = 0; i < a.length; i++) {
    if (!a[i].structurallyEquals(b[i])) {
      return false;
    }
  }
  return true;
}
