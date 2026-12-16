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

import 'package:source_span/source_span.dart';

import '../runtime/lazy_source_span.dart';
import '../third_party/unicode/unicode_tables.g.dart';
import 'ast.dart';

const int _maxNestingDepth = 1024;

const Set<String> _vFlagStringProperties = <String>{
  'Basic_Emoji',
  'Emoji_Keycap_Sequence',
  'RGI_Emoji_Modifier_Sequence',
  'RGI_Emoji_Flag_Sequence',
  'RGI_Emoji_Tag_Sequence',
  'RGI_Emoji_ZWJ_Sequence',
  'RGI_Emoji',
};

/// Parses a Dart [RegExp] regular-subset [pattern] into a [RegexNode] AST.
///
/// Rejects syntax errors and non-regular or unsupported constructs (such as
/// backreferences, octal escapes, lookbehind, negative or non-trailing
/// lookahead, duplicate capture names, ES2025 inline flag modifiers, and
/// `v`-flag set operations / string properties) with a
/// [SourceSpanFormatException] whose span points to the exact offending UTF-16
/// range inside [pattern].
RegexNode parseRegex(
  String pattern, {
  bool unicode = true,
  bool caseSensitive = true,
  bool multiLine = false,
  bool dotAll = false,
  int maxRepeat = 1000,
  Uri? sourceUrl,
}) {
  RangeError.checkNotNegative(maxRepeat, 'maxRepeat');
  final parser = _RegexParser(
    pattern,
    unicode: unicode,
    caseSensitive: caseSensitive,
    multiLine: multiLine,
    dotAll: dotAll,
    maxRepeat: maxRepeat,
    sourceUrl: sourceUrl,
  );
  return parser.parse();
}

/// Lowers an unescaped string literal (`@ScanRule.string`) directly to AST
/// literal nodes without regex escaping.
///
/// When [unicode] is `true`, adjacent UTF-16 surrogate pairs are decoded into
/// single Unicode scalar [LiteralNode]s while lone surrogates remain standalone
/// code units. When [unicode] is `false`, each UTF-16 code unit becomes its own
/// [LiteralNode].
RegexNode parseStringLiteral(String value, {bool unicode = true}) {
  if (value.isEmpty) {
    return const EmptyNode(spanStart: 0, spanEnd: 0);
  }
  final nodes = <LiteralNode>[];
  var i = 0;
  while (i < value.length) {
    final unit = value.codeUnitAt(i);
    if (unicode &&
        _isLeadSurrogate(unit) &&
        i + 1 < value.length &&
        _isTrailSurrogate(value.codeUnitAt(i + 1))) {
      final cp = _combineSurrogates(unit, value.codeUnitAt(i + 1));
      nodes.add(LiteralNode(cp, spanStart: i, spanEnd: i + 2));
      i += 2;
      continue;
    }
    nodes.add(LiteralNode(unit, spanStart: i, spanEnd: i + 1));
    i++;
  }
  if (nodes.length == 1) {
    return nodes[0];
  }
  return SequenceNode(nodes, spanStart: 0, spanEnd: value.length);
}

final class _ParsedTerm {
  const _ParsedTerm(
    this.node, {
    required this.canQuantify,
    this.isDirectLookahead = false,
  });

  final RegexNode node;
  final bool canQuantify;
  final bool isDirectLookahead;
}

final class _BraceQuantifier {
  const _BraceQuantifier({
    required this.openBrace,
    required this.closeBrace,
    required this.minDigits,
    required this.maxDigits,
    required this.hasComma,
  });

  final int openBrace;
  final int closeBrace;
  final String minDigits;
  final String? maxDigits;
  final bool hasComma;
}

final class _RegexParser {
  _RegexParser(
    this.pattern, {
    required this.unicode,
    required this.caseSensitive,
    required this.multiLine,
    required this.dotAll,
    required this.maxRepeat,
    required this.sourceUrl,
  });

  final String pattern;
  final bool unicode;
  final bool caseSensitive;
  final bool multiLine;
  final bool dotAll;
  final int maxRepeat;
  final Uri? sourceUrl;

  int _pos = 0;
  int _depth = 0;
  int _captureCount = 0;
  final Set<String> _captureNames = <String>{};
  bool _sawUnescapedOpenBracketInClass = false;
  (int bsPos, int errEnd, bool inClass, bool hasAngle)? _firstDeferredK;

  int get _length => pattern.length;

  int _peek() => pattern.codeUnitAt(_pos);

  Never _fail(int start, int end, String message) {
    final file = createLazySourceFile(pattern, url: sourceUrl);
    throw SourceSpanFormatException(message, file.span(start, end));
  }

  RegexNode parse() {
    final root = _parseDisjunction();
    if (_pos < _length) {
      _fail(_pos, _pos + 1, "Unmatched ')'");
    }
    if (_firstDeferredK != null && _captureNames.isNotEmpty) {
      final (bsPos, errEnd, inClass, hasAngle) = _firstDeferredK!;
      _fail(
        bsPos,
        errEnd,
        hasAngle
            ? 'Named backreferences are not supported'
            : (inClass
                  ? r'Invalid escape "\k"'
                  : r'Invalid named reference "\k"'),
      );
    }
    _validateLookaheads(root, isTrailing: true, inLookahead: false);
    return root;
  }

  RegexNode _parseDisjunction() {
    final start = _pos;
    final first = _parseAlternative();
    if (_pos >= _length || _peek() != 0x7C /* | */ ) {
      return first;
    }
    final alternatives = <RegexNode>[first];
    while (_pos < _length && _peek() == 0x7C /* | */ ) {
      _pos++;
      alternatives.add(_parseAlternative());
    }
    return AlternationNode(alternatives, spanStart: start, spanEnd: _pos);
  }

  RegexNode _parseAlternative() {
    final start = _pos;
    final children = <RegexNode>[];
    while (_pos < _length) {
      final c = _peek();
      if (c == 0x7C /* | */ || c == 0x29 /* ) */ ) {
        break;
      }
      children.add(_parseTerm());
    }
    if (children.isEmpty) {
      return EmptyNode(spanStart: start, spanEnd: start);
    }
    if (children.length == 1) {
      return children[0];
    }
    return SequenceNode(children, spanStart: start, spanEnd: _pos);
  }

  RegexNode _parseTerm() {
    final termStart = _pos;
    final c = _peek();
    final _ParsedTerm parsed;

    switch (c) {
      case 0x5E /* ^ */ :
        _pos++;
        parsed = _ParsedTerm(
          AssertionNode(
            multiLine ? AssertionKind.startOfLine : AssertionKind.startOfInput,
            spanStart: termStart,
            spanEnd: _pos,
          ),
          canQuantify: false,
        );
      case 0x24 /* $ */ :
        _pos++;
        parsed = _ParsedTerm(
          AssertionNode(
            multiLine ? AssertionKind.endOfLine : AssertionKind.endOfInput,
            spanStart: termStart,
            spanEnd: _pos,
          ),
          canQuantify: false,
        );
      case 0x2E /* . */ :
        _pos++;
        parsed = _ParsedTerm(
          DotNode(spanStart: termStart, spanEnd: _pos),
          canQuantify: true,
        );
      case 0x5B /* [ */ :
        parsed = _ParsedTerm(_parseCharClass(), canQuantify: true);
      case 0x28 /* ( */ :
        parsed = _parseGroup();
      case 0x5C /* \ */ :
        parsed = _parseAtomEscape();
      case 0x2A /* * */ || 0x2B /* + */ || 0x3F /* ? */ :
        _fail(termStart, termStart + 1, 'Nothing to repeat');
      case 0x7B /* { */ :
        final brace = _tryParseBraceQuantifier();
        if (brace != null) {
          if (_pos < _length && _peek() == 0x3F /* ? */ ) {
            _pos++;
          }
          _fail(brace.openBrace, _pos, 'Nothing to repeat');
        }
        if (unicode) {
          _fail(
            termStart,
            _incompleteBraceEnd(termStart),
            'Incomplete or lone quantifier "{"',
          );
        }
        _pos = termStart + 1;
        parsed = _ParsedTerm(
          LiteralNode(0x7B, spanStart: termStart, spanEnd: _pos),
          canQuantify: true,
        );
      case 0x7D /* } */ :
        if (unicode) {
          _fail(termStart, termStart + 1, "Lone closing '}'");
        }
        _pos++;
        parsed = _ParsedTerm(
          LiteralNode(0x7D, spanStart: termStart, spanEnd: _pos),
          canQuantify: true,
        );
      case 0x5D /* ] */ :
        if (unicode) {
          if (_sawUnescapedOpenBracketInClass) {
            _fail(
              termStart,
              termStart + 1,
              "Unexpected ']' (nested character classes / RegExp v-flag set "
              'operations are not supported)',
            );
          }
          _fail(termStart, termStart + 1, "Lone closing ']'");
        }
        _pos++;
        parsed = _ParsedTerm(
          LiteralNode(0x5D, spanStart: termStart, spanEnd: _pos),
          canQuantify: true,
        );
      default:
        final cp = _readRawCodePoint(unicodeMode: unicode);
        parsed = _ParsedTerm(
          LiteralNode(cp, spanStart: termStart, spanEnd: _pos),
          canQuantify: true,
        );
    }

    return _parseOptionalQuantifier(parsed, termStart);
  }

  RegexNode _parseOptionalQuantifier(_ParsedTerm term, int termStart) {
    if (_pos >= _length) {
      return term.node;
    }
    final qStart = _pos;
    final c = _peek();

    if (c == 0x2A /* * */ || c == 0x2B /* + */ || c == 0x3F /* ? */ ) {
      _pos++;
      final greedy = _pos >= _length || _peek() != 0x3F /* ? */;
      if (!greedy) {
        _pos++;
      }
      if (!term.canQuantify) {
        _fail(
          qStart,
          _pos,
          term.isDirectLookahead
              ? 'Lookahead assertion cannot be quantified'
              : 'Nothing to repeat',
        );
      }
      final int min;
      final int? max;
      if (c == 0x2A /* * */ ) {
        min = 0;
        max = null;
      } else if (c == 0x2B /* + */ ) {
        min = 1;
        max = null;
      } else {
        min = 0;
        max = 1;
      }
      return QuantifierNode(
        term.node,
        min: min,
        max: max,
        greedy: greedy,
        spanStart: termStart,
        spanEnd: _pos,
      );
    }

    if (c == 0x7B /* { */ ) {
      final brace = _tryParseBraceQuantifier();
      if (brace == null) {
        if (unicode) {
          _fail(
            qStart,
            _incompleteBraceEnd(qStart),
            'Incomplete or lone quantifier "{"',
          );
        }
        _pos = qStart;
        return term.node;
      }

      final greedy = _pos >= _length || _peek() != 0x3F /* ? */;
      if (!greedy) {
        _pos++;
      }
      final qEnd = _pos;
      if (!term.canQuantify) {
        _fail(
          brace.openBrace,
          qEnd,
          term.isDirectLookahead
              ? 'Lookahead assertion cannot be quantified'
              : 'Nothing to repeat',
        );
      }

      final minStr = _stripLeadingZeros(brace.minDigits);
      final maxStr = brace.maxDigits == null
          ? null
          : _stripLeadingZeros(brace.maxDigits!);
      final braceEnd = brace.closeBrace + 1;

      if (maxStr != null && _compareDecimal(minStr, maxStr) > 0) {
        _fail(
          brace.openBrace,
          braceEnd,
          'Quantifier numbers out of order: min ($minStr) > max ($maxStr)',
        );
      }

      final minVal = _parseCappedDecimal(minStr, maxRepeat);
      if (minVal == null) {
        _fail(
          brace.openBrace,
          braceEnd,
          'Quantifier repetition count exceeds maxRepeat ($maxRepeat)',
        );
      }

      final int? maxVal;
      if (!brace.hasComma) {
        maxVal = minVal;
      } else if (maxStr == null) {
        maxVal = null;
      } else {
        maxVal = _parseCappedDecimal(maxStr, maxRepeat);
        if (maxVal == null) {
          _fail(
            brace.openBrace,
            braceEnd,
            'Quantifier repetition count exceeds maxRepeat ($maxRepeat)',
          );
        }
      }

      return QuantifierNode(
        term.node,
        min: minVal,
        max: maxVal,
        greedy: greedy,
        spanStart: termStart,
        spanEnd: qEnd,
      );
    }

    return term.node;
  }

  _BraceQuantifier? _tryParseBraceQuantifier() {
    final openBrace = _pos;
    var i = openBrace + 1;
    final minStart = i;
    while (i < _length && _isAsciiDigit(pattern.codeUnitAt(i))) {
      i++;
    }
    if (i == minStart || i >= _length) {
      return null;
    }
    final minDigits = pattern.substring(minStart, i);

    var hasComma = false;
    String? maxDigits;
    if (pattern.codeUnitAt(i) == 0x2C /* , */ ) {
      hasComma = true;
      i++;
      final maxStart = i;
      while (i < _length && _isAsciiDigit(pattern.codeUnitAt(i))) {
        i++;
      }
      if (i > maxStart) {
        maxDigits = pattern.substring(maxStart, i);
      }
    }

    if (i >= _length || pattern.codeUnitAt(i) != 0x7D /* } */ ) {
      return null;
    }
    _pos = i + 1;
    return _BraceQuantifier(
      openBrace: openBrace,
      closeBrace: i,
      minDigits: minDigits,
      maxDigits: maxDigits,
      hasComma: hasComma,
    );
  }

  int _incompleteBraceEnd(int openBrace) {
    var i = openBrace + 1;
    var onlyDigitsOrComma = true;
    while (i < _length) {
      final c = pattern.codeUnitAt(i);
      if (c == 0x7D /* } */ ) {
        return i + 1;
      }
      if (_isSyntaxChar(c)) {
        return openBrace + 1;
      }
      if (!_isAsciiDigit(c) && c != 0x2C /* , */ ) {
        onlyDigitsOrComma = false;
      }
      i++;
    }
    if (i > openBrace + 1 && onlyDigitsOrComma) {
      return i;
    }
    return openBrace + 1;
  }

  // --- Groups ---

  _ParsedTerm _parseGroup() {
    final openParen = _pos++;
    if (++_depth > _maxNestingDepth) {
      _depth--;
      _fail(openParen, openParen + 1, 'Maximum group nesting depth exceeded');
    }
    try {
      if (_pos >= _length) {
        _fail(openParen, _length, 'Unterminated group');
      }
      if (_peek() != 0x3F /* ? */ ) {
        final index = ++_captureCount;
        final body = _parseDisjunction();
        if (_pos >= _length || _peek() != 0x29 /* ) */ ) {
          _fail(openParen, _length, 'Unterminated group');
        }
        _pos++;
        return _ParsedTerm(
          CaptureNode(
            index: index,
            name: null,
            body: body,
            spanStart: openParen,
            spanEnd: _pos,
          ),
          canQuantify: true,
        );
      }

      _pos++; // consume '?'
      if (_pos >= _length) {
        _fail(openParen, _length, 'Invalid group syntax');
      }

      final next = _peek();
      if (next == 0x3A /* : */ ) {
        _pos++;
        final body = _parseDisjunction();
        if (_pos >= _length || _peek() != 0x29 /* ) */ ) {
          _fail(openParen, _length, 'Unterminated group');
        }
        _pos++;
        return _ParsedTerm(body, canQuantify: true);
      }

      if (next == 0x3D /* = */ ) {
        _pos++;
        final body = _parseDisjunction();
        if (_pos >= _length || _peek() != 0x29 /* ) */ ) {
          _fail(openParen, _length, 'Unterminated group');
        }
        _pos++;
        return _ParsedTerm(
          LookaheadNode(body, spanStart: openParen, spanEnd: _pos),
          canQuantify: false,
          isDirectLookahead: true,
        );
      }

      if (next == 0x21 /* ! */ ) {
        _fail(
          openParen,
          openParen + 3,
          'Negative lookahead "(?!...)" is not supported',
        );
      }

      if (next == 0x3C /* < */ ) {
        _pos++;
        if (_pos < _length) {
          final afterLt = _peek();
          if (afterLt == 0x3D /* = */ ) {
            _fail(
              openParen,
              openParen + 4,
              'Lookbehind "(?<=...)" is not supported',
            );
          }
          if (afterLt == 0x21 /* ! */ ) {
            _fail(
              openParen,
              openParen + 4,
              'Lookbehind "(?<!...)" is not supported',
            );
          }
        }
        final (decodedName, nameStart, nameEnd) = _parseCaptureGroupName(
          openParen,
        );
        if (!_captureNames.add(decodedName)) {
          _fail(
            nameStart,
            nameEnd,
            "Duplicate capture group name '$decodedName'",
          );
        }
        final index = ++_captureCount;
        final body = _parseDisjunction();
        if (_pos >= _length || _peek() != 0x29 /* ) */ ) {
          _fail(openParen, _length, 'Unterminated group');
        }
        _pos++;
        return _ParsedTerm(
          CaptureNode(
            index: index,
            name: decodedName,
            body: body,
            spanStart: openParen,
            spanEnd: _pos,
          ),
          canQuantify: true,
        );
      }

      if (next == 0x69 /* i */ ||
          next == 0x6D /* m */ ||
          next == 0x73 /* s */ ||
          next == 0x2D /* - */ ) {
        while (_pos < _length) {
          final m = _peek();
          if (m == 0x69 || m == 0x6D || m == 0x73 || m == 0x2D) {
            _pos++;
          } else {
            break;
          }
        }
        if (_pos < _length && _peek() == 0x3A /* : */ ) {
          _pos++;
        }
        _fail(
          openParen,
          _pos,
          'Inline flag modifiers "(?...:...)" are not supported',
        );
      }

      _readRawCodePoint(unicodeMode: true);
      _fail(openParen, _pos, 'Invalid group syntax');
    } finally {
      _depth--;
    }
  }

  /// Parses `RegExpIdentifierName` inside `(?<name>...)`.
  ///
  /// Per ECMA-262, capture group names ALWAYS parse in `[+UnicodeMode]` even
  /// when the enclosing pattern has `unicode: false`.
  (String name, int nameStart, int nameEnd) _parseCaptureGroupName(
    int openParen,
  ) {
    final nameStart = _pos;
    if (_pos >= _length) {
      _fail(openParen, _length, 'Unterminated capture group name');
    }
    if (_peek() == 0x3E /* > */ ) {
      _fail(openParen, _pos + 1, 'Empty capture group name');
    }

    final buffer = StringBuffer();
    var isFirst = true;
    while (_pos < _length && _peek() != 0x3E /* > */ ) {
      final charStart = _pos;
      final int cp;
      if (_peek() == 0x5C /* \ */ ) {
        _pos++;
        if (_pos >= _length) {
          _fail(openParen, _length, 'Unterminated capture group name');
        }
        if (_peek() != 0x75 /* u */ ) {
          if (_peek() != 0x3E /* > */ ) {
            _readRawCodePoint(unicodeMode: true);
          }
          _fail(
            charStart,
            _pos,
            'Invalid Unicode escape in capture group name',
          );
        }
        _pos++; // consume 'u'
        cp = _parseUnicodeEscape(
          unicodeMode: true,
          bsPos: charStart,
          stopChar: 0x3E,
        )!;
      } else {
        cp = _readRawCodePoint(unicodeMode: true);
      }

      final charEnd = _pos;
      final valid = isFirst
          ? (cp == 0x24 || cp == 0x5F || isUnicodeIdStart(cp))
          : (cp == 0x24 ||
                cp == 0x5F ||
                cp == 0x200C ||
                cp == 0x200D ||
                isUnicodeIdContinue(cp));
      if (!valid) {
        _fail(charStart, charEnd, 'Invalid character in capture group name');
      }
      buffer.writeCharCode(cp);
      isFirst = false;
    }

    if (_pos >= _length || _peek() != 0x3E /* > */ ) {
      _fail(openParen, _length, 'Unterminated capture group name');
    }
    final nameEnd = _pos;
    _pos++; // consume '>'
    return (buffer.toString(), nameStart, nameEnd);
  }

  // --- Character classes [...] ---

  CharClassNode _parseCharClass() {
    final openBracket = _pos++;
    final negated = _pos < _length && _peek() == 0x5E /* ^ */;
    if (negated) {
      _pos++;
    }

    final items = <CharClassItem>[];
    while (_pos < _length && _peek() != 0x5D /* ] */ ) {
      final first = _parseClassAtom(openBracket);

      if (_pos < _length &&
          _peek() == 0x2D /* - */ &&
          _pos + 1 < _length &&
          pattern.codeUnitAt(_pos + 1) != 0x5D /* ] */ ) {
        final dashPos = _pos++;
        final second = _parseClassAtom(openBracket);

        if (first is CharClassLiteral && second is CharClassLiteral) {
          if (first.codePoint > second.codePoint) {
            _fail(
              first.spanStart,
              second.spanEnd,
              'Character class range out of order',
            );
          }
          items.add(
            CharClassRange(
              first.codePoint,
              second.codePoint,
              spanStart: first.spanStart,
              spanEnd: second.spanEnd,
            ),
          );
        } else if (unicode) {
          _fail(
            first.spanStart,
            second.spanEnd,
            'Character class escape cannot be used as a range endpoint',
          );
        } else {
          // Annex B: ClassAtom - ClassAtom where either endpoint is a
          // ClassEscape evaluates to {first, '-', second} (consuming second).
          items.add(first);
          items.add(
            CharClassLiteral(0x2D, spanStart: dashPos, spanEnd: dashPos + 1),
          );
          items.add(second);
        }
      } else {
        items.add(first);
      }
    }

    if (_pos >= _length || _peek() != 0x5D /* ] */ ) {
      _fail(openBracket, _length, 'Unterminated character class');
    }
    _pos++; // consume ']'
    return CharClassNode(
      items,
      negated: negated,
      spanStart: openBracket,
      spanEnd: _pos,
    );
  }

  CharClassItem _parseClassAtom(int openBracket) {
    final start = _pos;
    final c = _peek();
    if (c == 0x5C /* \ */ ) {
      return _parseClassEscape(openBracket);
    }
    if (c == 0x5B /* [ */ ) {
      _sawUnescapedOpenBracketInClass = true;
    }
    final cp = _readRawCodePoint(unicodeMode: unicode);
    return CharClassLiteral(cp, spanStart: start, spanEnd: _pos);
  }

  // --- Escapes ---

  _ParsedTerm _parseAtomEscape() {
    final bsPos = _pos++;
    if (_pos >= _length) {
      _fail(bsPos, _length, r'Trailing "\" at end of pattern');
    }
    final c = pattern.codeUnitAt(_pos++);

    switch (c) {
      case 0x62 /* b */ :
        return _ParsedTerm(
          AssertionNode(
            AssertionKind.wordBoundary,
            spanStart: bsPos,
            spanEnd: _pos,
          ),
          canQuantify: false,
        );
      case 0x42 /* B */ :
        return _ParsedTerm(
          AssertionNode(
            AssertionKind.nonWordBoundary,
            spanStart: bsPos,
            spanEnd: _pos,
          ),
          canQuantify: false,
        );
      case 0x64 /* d */ :
        return _standaloneShorthand(ShorthandClass.digit, bsPos, _pos);
      case 0x44 /* D */ :
        return _standaloneShorthand(ShorthandClass.nonDigit, bsPos, _pos);
      case 0x73 /* s */ :
        return _standaloneShorthand(ShorthandClass.whitespace, bsPos, _pos);
      case 0x53 /* S */ :
        return _standaloneShorthand(ShorthandClass.nonWhitespace, bsPos, _pos);
      case 0x77 /* w */ :
        return _standaloneShorthand(ShorthandClass.word, bsPos, _pos);
      case 0x57 /* W */ :
        return _standaloneShorthand(ShorthandClass.nonWord, bsPos, _pos);
      case 0x74 /* t */ :
        return _literalTerm(0x09, bsPos, _pos);
      case 0x6E /* n */ :
        return _literalTerm(0x0A, bsPos, _pos);
      case 0x76 /* v */ :
        return _literalTerm(0x0B, bsPos, _pos);
      case 0x66 /* f */ :
        return _literalTerm(0x0C, bsPos, _pos);
      case 0x72 /* r */ :
        return _literalTerm(0x0D, bsPos, _pos);
      case 0x30 /* 0 */ :
        if (_pos < _length && _isAsciiDigit(_peek())) {
          while (_pos < _length && _isAsciiDigit(_peek())) {
            _pos++;
          }
          _fail(bsPos, _pos, 'Octal and decimal escapes are not supported');
        }
        return _literalTerm(0x00, bsPos, _pos);
      case >= 0x31 && <= 0x39 /* 1..9 */ :
        while (_pos < _length && _isAsciiDigit(_peek())) {
          _pos++;
        }
        _fail(
          bsPos,
          _pos,
          'Backreferences and octal escapes are not supported',
        );
      case 0x63 /* c */ :
        if (_pos < _length && _isAsciiLetter(_peek())) {
          final unit = pattern.codeUnitAt(_pos++);
          return _literalTerm(unit & 0x1F, bsPos, _pos);
        }
        if (unicode) {
          if (_pos < _length) {
            _readRawCodePoint(unicodeMode: true);
          }
          _fail(bsPos, _pos, 'Invalid control escape');
        }
        // Annex B outside [...]: emit literal '\' and leave 'c' unconsumed.
        _pos = bsPos + 1;
        return _literalTerm(0x5C, bsPos, _pos);
      case 0x78 /* x */ :
        final cp = _parseHexEscape(bsPos: bsPos, stopChar: -1);
        if (cp != null) {
          return _literalTerm(cp, bsPos, _pos);
        }
        return _literalTerm(0x78, bsPos, _pos);
      case 0x75 /* u */ :
        final cp = _parseUnicodeEscape(
          unicodeMode: unicode,
          bsPos: bsPos,
          stopChar: -1,
        );
        if (cp != null) {
          return _literalTerm(cp, bsPos, _pos);
        }
        return _literalTerm(0x75, bsPos, _pos);
      case 0x70 /* p */ || 0x50 /* P */ :
        if (!unicode) {
          return _literalTerm(c, bsPos, _pos);
        }
        final prop = _parseUnicodePropertyEscape(
          bsPos: bsPos,
          negated: c == 0x50,
        );
        // Wrap with outer negated: false so M3 preserves ECMA-262 /iu
        // complement-then-fold semantics for standalone \P{...}.
        return _ParsedTerm(
          CharClassNode(
            <CharClassItem>[prop],
            negated: false,
            spanStart: prop.spanStart,
            spanEnd: prop.spanEnd,
          ),
          canQuantify: true,
        );
      case 0x6B /* k */ :
        if (_pos < _length && _peek() == 0x3C /* < */ ) {
          final close = pattern.indexOf('>', _pos + 1);
          final errEnd = close < 0 ? _length : close + 1;
          if (unicode || _captureNames.isNotEmpty) {
            _fail(bsPos, errEnd, 'Named backreferences are not supported');
          }
          _firstDeferredK ??= (bsPos, errEnd, false, true);
          return _literalTerm(0x6B, bsPos, _pos);
        }
        if (unicode || _captureNames.isNotEmpty) {
          _fail(bsPos, _pos, r'Invalid named reference "\k"');
        }
        _firstDeferredK ??= (bsPos, _pos, false, false);
        return _literalTerm(0x6B, bsPos, _pos);
      default:
        if (_isSyntaxChar(c) || c == 0x2F /* / */ ) {
          return _literalTerm(c, bsPos, _pos);
        }
        if (unicode) {
          if (_isLeadSurrogate(c) &&
              _pos < _length &&
              _isTrailSurrogate(_peek())) {
            _pos++;
          }
          _fail(bsPos, _pos, 'Invalid escape sequence');
        }
        return _literalTerm(c, bsPos, _pos);
    }
  }

  CharClassItem _parseClassEscape(int openBracket) {
    final bsPos = _pos++;
    if (_pos >= _length) {
      _fail(openBracket, _length, 'Unterminated character class');
    }
    final c = pattern.codeUnitAt(_pos++);

    switch (c) {
      case 0x62 /* b */ :
        return CharClassLiteral(0x08, spanStart: bsPos, spanEnd: _pos);
      case 0x42 /* B */ :
        if (unicode) {
          _fail(bsPos, _pos, r'Invalid escape "\B" inside character class');
        }
        return CharClassLiteral(0x42, spanStart: bsPos, spanEnd: _pos);
      case 0x64 /* d */ :
        return CharClassShorthand(
          ShorthandClass.digit,
          spanStart: bsPos,
          spanEnd: _pos,
        );
      case 0x44 /* D */ :
        return CharClassShorthand(
          ShorthandClass.nonDigit,
          spanStart: bsPos,
          spanEnd: _pos,
        );
      case 0x73 /* s */ :
        return CharClassShorthand(
          ShorthandClass.whitespace,
          spanStart: bsPos,
          spanEnd: _pos,
        );
      case 0x53 /* S */ :
        return CharClassShorthand(
          ShorthandClass.nonWhitespace,
          spanStart: bsPos,
          spanEnd: _pos,
        );
      case 0x77 /* w */ :
        return CharClassShorthand(
          ShorthandClass.word,
          spanStart: bsPos,
          spanEnd: _pos,
        );
      case 0x57 /* W */ :
        return CharClassShorthand(
          ShorthandClass.nonWord,
          spanStart: bsPos,
          spanEnd: _pos,
        );
      case 0x74 /* t */ :
        return CharClassLiteral(0x09, spanStart: bsPos, spanEnd: _pos);
      case 0x6E /* n */ :
        return CharClassLiteral(0x0A, spanStart: bsPos, spanEnd: _pos);
      case 0x76 /* v */ :
        return CharClassLiteral(0x0B, spanStart: bsPos, spanEnd: _pos);
      case 0x66 /* f */ :
        return CharClassLiteral(0x0C, spanStart: bsPos, spanEnd: _pos);
      case 0x72 /* r */ :
        return CharClassLiteral(0x0D, spanStart: bsPos, spanEnd: _pos);
      case 0x30 /* 0 */ :
        if (_pos < _length && _isAsciiDigit(_peek())) {
          while (_pos < _length && _isAsciiDigit(_peek())) {
            _pos++;
          }
          _fail(bsPos, _pos, 'Octal and decimal escapes are not supported');
        }
        return CharClassLiteral(0x00, spanStart: bsPos, spanEnd: _pos);
      case >= 0x31 && <= 0x39 /* 1..9 */ :
        while (_pos < _length && _isAsciiDigit(_peek())) {
          _pos++;
        }
        _fail(bsPos, _pos, 'Octal and decimal escapes are not supported');
      case 0x63 /* c */ :
        if (_pos < _length) {
          final next = _peek();
          if (_isAsciiLetter(next) ||
              (!unicode && (_isAsciiDigit(next) || next == 0x5F /* _ */ ))) {
            _pos++;
            return CharClassLiteral(
              next & 0x1F,
              spanStart: bsPos,
              spanEnd: _pos,
            );
          }
        }
        if (unicode) {
          if (_pos < _length && _peek() != 0x5D /* ] */ ) {
            _readRawCodePoint(unicodeMode: true);
          }
          _fail(bsPos, _pos, 'Invalid control escape');
        }
        // Annex B inside [...]: emit literal '\' and leave 'c' unconsumed.
        _pos = bsPos + 1;
        return CharClassLiteral(0x5C, spanStart: bsPos, spanEnd: _pos);
      case 0x78 /* x */ :
        final cp = _parseHexEscape(bsPos: bsPos, stopChar: 0x5D);
        return CharClassLiteral(cp ?? 0x78, spanStart: bsPos, spanEnd: _pos);
      case 0x75 /* u */ :
        final cp = _parseUnicodeEscape(
          unicodeMode: unicode,
          bsPos: bsPos,
          stopChar: 0x5D,
        );
        return CharClassLiteral(cp ?? 0x75, spanStart: bsPos, spanEnd: _pos);
      case 0x70 /* p */ || 0x50 /* P */ :
        if (!unicode) {
          return CharClassLiteral(c, spanStart: bsPos, spanEnd: _pos);
        }
        return _parseUnicodePropertyEscape(bsPos: bsPos, negated: c == 0x50);
      case 0x6B /* k */ :
        if (unicode || _captureNames.isNotEmpty) {
          _fail(bsPos, _pos, r'Invalid escape "\k"');
        }
        _firstDeferredK ??= (bsPos, _pos, true, false);
        return CharClassLiteral(0x6B, spanStart: bsPos, spanEnd: _pos);
      case 0x71 /* q */ :
        if (unicode && _pos < _length && _peek() == 0x7B /* { */ ) {
          var errEnd = _pos + 1;
          for (var k = _pos + 1; k < _length; k++) {
            final ch = pattern.codeUnitAt(k);
            if (ch == 0x7D /* } */ ) {
              errEnd = k + 1;
              break;
            }
            if (ch == 0x5D /* ] */ ) {
              break;
            }
          }
          _fail(
            bsPos,
            errEnd,
            r'RegExp v-flag string literal "\q{...}" is not supported',
          );
        }
        if (unicode) {
          _fail(bsPos, _pos, 'Invalid escape sequence');
        }
        return CharClassLiteral(0x71, spanStart: bsPos, spanEnd: _pos);
      case 0x2D /* - */ :
        return CharClassLiteral(0x2D, spanStart: bsPos, spanEnd: _pos);
      default:
        if (_isSyntaxChar(c) || c == 0x2F /* / */ ) {
          return CharClassLiteral(c, spanStart: bsPos, spanEnd: _pos);
        }
        if (unicode) {
          if (_isLeadSurrogate(c) &&
              _pos < _length &&
              _isTrailSurrogate(_peek())) {
            _pos++;
          }
          _fail(bsPos, _pos, 'Invalid escape sequence');
        }
        return CharClassLiteral(c, spanStart: bsPos, spanEnd: _pos);
    }
  }

  _ParsedTerm _standaloneShorthand(ShorthandClass kind, int start, int end) =>
      _ParsedTerm(
        CharClassNode(
          <CharClassItem>[
            CharClassShorthand(kind, spanStart: start, spanEnd: end),
          ],
          negated: false,
          spanStart: start,
          spanEnd: end,
        ),
        canQuantify: true,
      );

  _ParsedTerm _literalTerm(int codePoint, int start, int end) => _ParsedTerm(
    LiteralNode(codePoint, spanStart: start, spanEnd: end),
    canQuantify: true,
  );

  int? _parseHexEscape({required int bsPos, required int stopChar}) {
    if (_pos + 2 <= _length) {
      final h1 = _hexValue(pattern.codeUnitAt(_pos));
      final h2 = _hexValue(pattern.codeUnitAt(_pos + 1));
      if (h1 >= 0 && h2 >= 0) {
        _pos += 2;
        return (h1 << 4) | h2;
      }
    }
    if (!unicode) {
      return null;
    }
    if (_pos < _length && _peek() != stopChar) {
      if (_hexValue(_peek()) >= 0) {
        _pos++;
        if (_pos < _length && _peek() != stopChar) {
          _readRawCodePoint(unicodeMode: true);
        }
      } else {
        _readRawCodePoint(unicodeMode: true);
      }
    }
    _fail(bsPos, _pos, 'Invalid hex escape');
  }

  int? _parseUnicodeEscape({
    required bool unicodeMode,
    required int bsPos,
    required int stopChar,
  }) {
    if (unicodeMode && _pos < _length && _peek() == 0x7B /* { */ ) {
      _pos++; // consume '{'
      var hasDigits = false;
      var cp = 0;
      var overflow = false;
      while (_pos < _length) {
        final h = _hexValue(_peek());
        if (h < 0) {
          break;
        }
        hasDigits = true;
        if (!overflow) {
          cp = (cp << 4) | h;
          if (cp >= maxUnicodeCodePoint) {
            overflow = true;
          }
        }
        _pos++;
      }
      if (_pos < _length && _peek() == 0x7D /* } */ ) {
        _pos++; // consume '}'
        if (!hasDigits) {
          _fail(bsPos, _pos, 'Invalid Unicode code point escape');
        }
        if (overflow) {
          _fail(bsPos, _pos, 'Unicode code point escape exceeds 0x10FFFF');
        }
        // Braced \u{...} escapes NEVER fuse with a following surrogate escape.
        return cp;
      }
      // Unterminated or non-hex char inside \u{...}.
      var errEnd = _pos;
      while (errEnd < _length) {
        final ch = pattern.codeUnitAt(errEnd);
        if (ch == 0x7D /* } */ ) {
          errEnd++;
          break;
        }
        if (ch == stopChar) {
          break;
        }
        errEnd++;
      }
      _fail(bsPos, errEnd, 'Invalid Unicode code point escape');
    }

    final u1 = _tryReadHex4(_pos);
    if (u1 != null) {
      _pos += 4;
      if (unicodeMode &&
          _isLeadSurrogate(u1) &&
          _pos + 6 <= _length &&
          pattern.codeUnitAt(_pos) == 0x5C /* \ */ &&
          pattern.codeUnitAt(_pos + 1) == 0x75 /* u */ ) {
        final u2 = _tryReadHex4(_pos + 2);
        if (u2 != null && _isTrailSurrogate(u2)) {
          _pos += 6;
          return _combineSurrogates(u1, u2);
        }
      }
      return u1;
    }

    if (!unicodeMode) {
      return null;
    }

    var count = 0;
    while (count < 4 && _pos < _length && _hexValue(_peek()) >= 0) {
      _pos++;
      count++;
    }
    if (count < 4 && _pos < _length && _peek() != stopChar) {
      _readRawCodePoint(unicodeMode: true);
    }
    _fail(bsPos, _pos, 'Invalid Unicode escape');
  }

  int? _tryReadHex4(int offset) {
    if (offset + 4 > _length) {
      return null;
    }
    final h0 = _hexValue(pattern.codeUnitAt(offset));
    final h1 = _hexValue(pattern.codeUnitAt(offset + 1));
    final h2 = _hexValue(pattern.codeUnitAt(offset + 2));
    final h3 = _hexValue(pattern.codeUnitAt(offset + 3));
    if (h0 < 0 || h1 < 0 || h2 < 0 || h3 < 0) {
      return null;
    }
    return (h0 << 12) | (h1 << 8) | (h2 << 4) | h3;
  }

  CharClassUnicodeProperty _parseUnicodePropertyEscape({
    required int bsPos,
    required bool negated,
  }) {
    if (_pos >= _length || _peek() != 0x7B /* { */ ) {
      _fail(bsPos, _pos, 'Invalid Unicode property escape: expected "{"');
    }
    _pos++; // consume '{'
    final closeBrace = pattern.indexOf('}', _pos);
    if (closeBrace < 0) {
      _fail(bsPos, _length, 'Unterminated Unicode property escape');
    }
    final inner = pattern.substring(_pos, closeBrace);
    _pos = closeBrace + 1;

    if (inner.isEmpty) {
      _fail(bsPos, _pos, 'Empty Unicode property escape');
    }

    final eq = inner.indexOf('=');
    final String name;
    final String? value;
    if (eq >= 0) {
      name = inner.substring(0, eq);
      value = inner.substring(eq + 1);
      if (!_isAsciiPropertyName(name) || !_isAsciiPropertyValue(value)) {
        _fail(bsPos, _pos, "Invalid Unicode property expression '$inner'");
      }
    } else {
      name = inner;
      value = null;
      if (!_isAsciiPropertyValue(name)) {
        _fail(bsPos, _pos, "Invalid Unicode property expression '$inner'");
      }
    }

    if (lookupUnicodeProperty(name, value) == null) {
      if (value == null && _vFlagStringProperties.contains(name)) {
        _fail(
          bsPos,
          _pos,
          "Unicode property of strings '$name' (RegExp v-flag) is not "
          'supported',
        );
      }
      _fail(bsPos, _pos, "Unknown or unsupported Unicode property '$inner'");
    }

    return CharClassUnicodeProperty(
      name,
      value,
      negated: negated,
      spanStart: bsPos,
      spanEnd: _pos,
    );
  }

  int _readRawCodePoint({required bool unicodeMode}) {
    final u = pattern.codeUnitAt(_pos++);
    if (unicodeMode &&
        _isLeadSurrogate(u) &&
        _pos < _length &&
        _isTrailSurrogate(pattern.codeUnitAt(_pos))) {
      final trail = pattern.codeUnitAt(_pos++);
      return _combineSurrogates(u, trail);
    }
    return u;
  }

  // --- Post-parse lookahead validation ---

  void _validateLookaheads(
    RegexNode node, {
    required bool isTrailing,
    required bool inLookahead,
  }) {
    switch (node) {
      case EmptyNode() ||
          LiteralNode() ||
          CharClassNode() ||
          DotNode() ||
          AssertionNode():
        return;
      case AlternationNode(:final alternatives):
        for (final alt in alternatives) {
          _validateLookaheads(
            alt,
            isTrailing: isTrailing,
            inLookahead: inLookahead,
          );
        }
      case SequenceNode(:final children):
        for (var i = 0; i < children.length; i++) {
          final isLast = i == children.length - 1;
          _validateLookaheads(
            children[i],
            isTrailing: isTrailing && isLast,
            inLookahead: inLookahead,
          );
        }
      case QuantifierNode(:final body):
        _validateLookaheads(body, isTrailing: false, inLookahead: inLookahead);
      case CaptureNode(:final body):
        _validateLookaheads(body, isTrailing: false, inLookahead: inLookahead);
      case LookaheadNode(:final body, :final spanStart, :final spanEnd):
        if (inLookahead) {
          _fail(
            spanStart,
            spanEnd,
            'Nested lookahead "(?=...)" is not supported',
          );
        }
        if (!isTrailing) {
          _fail(
            spanStart,
            spanEnd,
            'Positive lookahead "(?=...)" is only allowed at the end of a '
            'rule or top-level alternation branch (outside capturing groups '
            'and quantifiers)',
          );
        }
        _validateLookaheads(body, isTrailing: false, inLookahead: true);
    }
  }
}

// --- Pure character & decimal helpers ---

bool _isLeadSurrogate(int unit) => unit >= 0xD800 && unit <= 0xDBFF;

bool _isTrailSurrogate(int unit) => unit >= 0xDC00 && unit <= 0xDFFF;

int _combineSurrogates(int lead, int trail) =>
    0x10000 + ((lead - 0xD800) << 10) + (trail - 0xDC00);

bool _isAsciiDigit(int c) => c >= 0x30 && c <= 0x39;

bool _isAsciiLetter(int c) =>
    (c >= 0x41 && c <= 0x5A) || (c >= 0x61 && c <= 0x7A);

int _hexValue(int c) {
  if (c >= 0x30 && c <= 0x39) {
    return c - 0x30;
  }
  if (c >= 0x41 && c <= 0x46) {
    return c - 0x41 + 10;
  }
  if (c >= 0x61 && c <= 0x66) {
    return c - 0x61 + 10;
  }
  return -1;
}

bool _isSyntaxChar(int c) => switch (c) {
  0x5E /* ^ */ ||
  0x24 /* $ */ ||
  0x5C /* \ */ ||
  0x2E /* . */ ||
  0x2A /* * */ ||
  0x2B /* + */ ||
  0x3F /* ? */ ||
  0x28 /* ( */ ||
  0x29 /* ) */ ||
  0x5B /* [ */ ||
  0x5D /* ] */ ||
  0x7B /* { */ ||
  0x7D /* } */ ||
  0x7C /* | */ => true,
  _ => false,
};

bool _isAsciiPropertyName(String s) {
  if (s.isEmpty) {
    return false;
  }
  for (var i = 0; i < s.length; i++) {
    final c = s.codeUnitAt(i);
    if (!_isAsciiLetter(c) && c != 0x5F /* _ */ ) {
      return false;
    }
  }
  return true;
}

bool _isAsciiPropertyValue(String s) {
  if (s.isEmpty) {
    return false;
  }
  for (var i = 0; i < s.length; i++) {
    final c = s.codeUnitAt(i);
    if (!_isAsciiLetter(c) && !_isAsciiDigit(c) && c != 0x5F /* _ */ ) {
      return false;
    }
  }
  return true;
}

String _stripLeadingZeros(String digits) {
  var i = 0;
  while (i < digits.length - 1 && digits.codeUnitAt(i) == 0x30) {
    i++;
  }
  return i == 0 ? digits : digits.substring(i);
}

int _compareDecimal(String a, String b) =>
    a.length != b.length ? a.length.compareTo(b.length) : a.compareTo(b);

int? _parseCappedDecimal(String normalizedDigits, int cap) {
  var value = 0;
  for (var i = 0; i < normalizedDigits.length; i++) {
    final digit = normalizedDigits.codeUnitAt(i) - 0x30;
    if (digit > cap || value > (cap - digit) ~/ 10) {
      return null;
    }
    value = value * 10 + digit;
  }
  return value;
}
