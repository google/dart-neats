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

import 'package:re2dart/src/syntax/ast.dart';
import 'package:re2dart/src/syntax/parser.dart';
import 'package:source_span/source_span.dart';
import 'package:test/test.dart';

final Uri _testSourceUrl = Uri.parse('package:re2dart_test/scanner.dart');

/// Asserts that [parseRegex] throws a [SourceSpanFormatException] whose span
/// exactly covers `[expectedStart, expectedEnd)` with [expectedText] and
/// [_testSourceUrl], and optionally matches [messageContains].
SourceSpanFormatException _expectParseError(
  String pattern, {
  required int expectedStart,
  required int expectedEnd,
  required String expectedText,
  String? messageContains,
  bool unicode = true,
  bool caseSensitive = true,
  bool multiLine = false,
  bool dotAll = false,
  int maxRepeat = 1000,
}) {
  SourceSpanFormatException? caught;
  try {
    parseRegex(
      pattern,
      unicode: unicode,
      caseSensitive: caseSensitive,
      multiLine: multiLine,
      dotAll: dotAll,
      maxRepeat: maxRepeat,
      sourceUrl: _testSourceUrl,
    );
  } on SourceSpanFormatException catch (e) {
    caught = e;
  }
  expect(
    caught,
    isNotNull,
    reason:
        'Expected SourceSpanFormatException for "$pattern" '
        '(unicode: $unicode)',
  );
  final error = caught!;
  final span = error.span;
  expect(span, isNotNull);
  expect(span!.start.offset, expectedStart, reason: 'start for "$pattern"');
  expect(span.end.offset, expectedEnd, reason: 'end for "$pattern"');
  expect(span.text, expectedText, reason: 'span text for "$pattern"');
  expect(span.sourceUrl, _testSourceUrl, reason: 'sourceUrl for "$pattern"');
  expect(error.message, isNotEmpty);
  if (messageContains != null) {
    expect(
      error.message.toLowerCase(),
      contains(messageContains.toLowerCase()),
      reason: 'message for "$pattern": ${error.message}',
    );
  }
  return error;
}

/// Recursively verifies `0 <= spanStart <= spanEnd <= patternLength` on every
/// node and character-class item in [node].
void _verifySpanInvariants(RegexNode node, int patternLength) {
  expect(node.spanStart, greaterThanOrEqualTo(0));
  expect(node.spanEnd, greaterThanOrEqualTo(node.spanStart));
  expect(node.spanEnd, lessThanOrEqualTo(patternLength));
  switch (node) {
    case EmptyNode() || LiteralNode() || DotNode() || AssertionNode():
      return;
    case CharClassNode(:final items):
      for (final item in items) {
        expect(item.spanStart, greaterThanOrEqualTo(node.spanStart));
        expect(item.spanEnd, greaterThanOrEqualTo(item.spanStart));
        expect(item.spanEnd, lessThanOrEqualTo(node.spanEnd));
      }
    case SequenceNode(:final children):
      for (final child in children) {
        _verifySpanInvariants(child, patternLength);
      }
    case AlternationNode(:final alternatives):
      for (final alt in alternatives) {
        _verifySpanInvariants(alt, patternLength);
      }
    case QuantifierNode(:final body):
      _verifySpanInvariants(body, patternLength);
    case CaptureNode(:final body):
      _verifySpanInvariants(body, patternLength);
    case LookaheadNode(:final body):
      _verifySpanInvariants(body, patternLength);
  }
}

void main() {
  group('parseStringLiteral', () {
    test('empty string produces EmptyNode(0, 0)', () {
      expect(
        parseStringLiteral(''),
        equals(const EmptyNode(spanStart: 0, spanEnd: 0)),
      );
      expect(
        parseStringLiteral('', unicode: false),
        equals(const EmptyNode(spanStart: 0, spanEnd: 0)),
      );
    });

    test('single BMP character produces LiteralNode', () {
      expect(
        parseStringLiteral('a'),
        equals(const LiteralNode(0x61, spanStart: 0, spanEnd: 1)),
      );
    });

    test('treats regex metacharacters as unescaped literals', () {
      const value = r'^a.*(b+)[c]\d$?';
      final ast = parseStringLiteral(value);
      expect(ast, isA<SequenceNode>());
      final seq = ast as SequenceNode;
      expect(seq.spanStart, 0);
      expect(seq.spanEnd, value.length);
      expect(seq.children.length, value.length);
      for (var i = 0; i < value.length; i++) {
        expect(
          seq.children[i],
          equals(
            LiteralNode(value.codeUnitAt(i), spanStart: i, spanEnd: i + 1),
          ),
        );
      }
    });

    test(
      'decodes surrogate pairs when unicode: true, keeps units when false',
      () {
        const emoji = '\uD83D\uDE00'; // U+1F600
        expect(
          parseStringLiteral(emoji, unicode: true),
          equals(const LiteralNode(0x1F600, spanStart: 0, spanEnd: 2)),
        );
        expect(
          parseStringLiteral(emoji, unicode: false),
          equals(
            SequenceNode(
              <RegexNode>[
                const LiteralNode(0xD83D, spanStart: 0, spanEnd: 1),
                const LiteralNode(0xDE00, spanStart: 1, spanEnd: 2),
              ],
              spanStart: 0,
              spanEnd: 2,
            ),
          ),
        );
      },
    );

    test('preserves lone surrogates alongside paired surrogates', () {
      const value = 'a\uD83D\uDE00\uD83Db\uDE00';
      expect(
        parseStringLiteral(value, unicode: true),
        equals(
          SequenceNode(
            <RegexNode>[
              const LiteralNode(0x61, spanStart: 0, spanEnd: 1),
              const LiteralNode(0x1F600, spanStart: 1, spanEnd: 3),
              const LiteralNode(0xD83D, spanStart: 3, spanEnd: 4),
              const LiteralNode(0x62, spanStart: 4, spanEnd: 5),
              const LiteralNode(0xDE00, spanStart: 5, spanEnd: 6),
            ],
            spanStart: 0,
            spanEnd: 6,
          ),
        ),
      );
      expect(
        parseStringLiteral(value, unicode: false),
        equals(
          SequenceNode(
            <RegexNode>[
              const LiteralNode(0x61, spanStart: 0, spanEnd: 1),
              const LiteralNode(0xD83D, spanStart: 1, spanEnd: 2),
              const LiteralNode(0xDE00, spanStart: 2, spanEnd: 3),
              const LiteralNode(0xD83D, spanStart: 3, spanEnd: 4),
              const LiteralNode(0x62, spanStart: 4, spanEnd: 5),
              const LiteralNode(0xDE00, spanStart: 5, spanEnd: 6),
            ],
            spanStart: 0,
            spanEnd: 6,
          ),
        ),
      );
    });
  });

  group('Basic productions, AST spans & JSON round-trip', () {
    test('empty pattern and empty alternation branches', () {
      expect(
        parseRegex(''),
        equals(const EmptyNode(spanStart: 0, spanEnd: 0)),
      );
      expect(
        parseRegex('|'),
        equals(
          AlternationNode(
            <RegexNode>[
              const EmptyNode(spanStart: 0, spanEnd: 0),
              const EmptyNode(spanStart: 1, spanEnd: 1),
            ],
            spanStart: 0,
            spanEnd: 1,
          ),
        ),
      );
      expect(
        parseRegex('a|'),
        equals(
          AlternationNode(
            <RegexNode>[
              const LiteralNode(0x61, spanStart: 0, spanEnd: 1),
              const EmptyNode(spanStart: 2, spanEnd: 2),
            ],
            spanStart: 0,
            spanEnd: 2,
          ),
        ),
      );
      expect(
        parseRegex('|a'),
        equals(
          AlternationNode(
            <RegexNode>[
              const EmptyNode(spanStart: 0, spanEnd: 0),
              const LiteralNode(0x61, spanStart: 1, spanEnd: 2),
            ],
            spanStart: 0,
            spanEnd: 2,
          ),
        ),
      );
      expect(
        parseRegex('a||b'),
        equals(
          AlternationNode(
            <RegexNode>[
              const LiteralNode(0x61, spanStart: 0, spanEnd: 1),
              const EmptyNode(spanStart: 2, spanEnd: 2),
              const LiteralNode(0x62, spanStart: 3, spanEnd: 4),
            ],
            spanStart: 0,
            spanEnd: 4,
          ),
        ),
      );
    });

    test('anchors respect multiLine flag and word boundaries', () {
      expect(
        parseRegex(r'^$\b\B', multiLine: false),
        equals(
          SequenceNode(
            <RegexNode>[
              const AssertionNode(
                AssertionKind.startOfInput,
                spanStart: 0,
                spanEnd: 1,
              ),
              const AssertionNode(
                AssertionKind.endOfInput,
                spanStart: 1,
                spanEnd: 2,
              ),
              const AssertionNode(
                AssertionKind.wordBoundary,
                spanStart: 2,
                spanEnd: 4,
              ),
              const AssertionNode(
                AssertionKind.nonWordBoundary,
                spanStart: 4,
                spanEnd: 6,
              ),
            ],
            spanStart: 0,
            spanEnd: 6,
          ),
        ),
      );
      expect(
        parseRegex(r'^$', multiLine: true),
        equals(
          SequenceNode(
            <RegexNode>[
              const AssertionNode(
                AssertionKind.startOfLine,
                spanStart: 0,
                spanEnd: 1,
              ),
              const AssertionNode(
                AssertionKind.endOfLine,
                spanStart: 1,
                spanEnd: 2,
              ),
            ],
            spanStart: 0,
            spanEnd: 2,
          ),
        ),
      );
    });

    test('dot node parses identically regardless of dotAll flag', () {
      expect(
        parseRegex('.', dotAll: false),
        equals(const DotNode(spanStart: 0, spanEnd: 1)),
      );
      expect(
        parseRegex('.', dotAll: true),
        equals(const DotNode(spanStart: 0, spanEnd: 1)),
      );
    });

    test('complex pattern exercises all 10 AST nodes and JSON round-trips', () {
      const pattern =
          r'^(?<word>[a-z\d\p{L}_]+?)\.(?:|x{2,4})\b(?=\P{White_Space}$)';
      final ast = parseRegex(pattern);
      _verifySpanInvariants(ast, pattern.length);
      final roundTripped = RegexNode.fromJson(ast.toJson());
      expect(roundTripped, equals(ast));
    });
  });

  group('UTF-16 2-level surrogate-pair fusion', () {
    test('all 9 fusion combinations in unicode: true mode', () {
      // 1. Raw + raw -> fused scalar U+1F600 (quantifier binds to whole scalar)
      expect(
        parseRegex('\uD83D\uDE00+'),
        equals(
          const QuantifierNode(
            LiteralNode(0x1F600, spanStart: 0, spanEnd: 2),
            min: 1,
            max: null,
            greedy: true,
            spanStart: 0,
            spanEnd: 3,
          ),
        ),
      );

      // 2. \uHHHH + \uHHHH -> fused scalar U+1F600
      expect(
        parseRegex(r'\uD83D\uDE00+'),
        equals(
          const QuantifierNode(
            LiteralNode(0x1F600, spanStart: 0, spanEnd: 12),
            min: 1,
            max: null,
            greedy: true,
            spanStart: 0,
            spanEnd: 13,
          ),
        ),
      );

      // 3. Raw lead + \uHHHH trail -> NOT fused
      expect(
        parseRegex('\uD83D\\uDE00'),
        equals(
          SequenceNode(
            <RegexNode>[
              const LiteralNode(0xD83D, spanStart: 0, spanEnd: 1),
              const LiteralNode(0xDE00, spanStart: 1, spanEnd: 7),
            ],
            spanStart: 0,
            spanEnd: 7,
          ),
        ),
      );

      // 4. \uHHHH lead + raw trail -> NOT fused
      expect(
        parseRegex('\\uD83D\uDE00'),
        equals(
          SequenceNode(
            <RegexNode>[
              const LiteralNode(0xD83D, spanStart: 0, spanEnd: 6),
              const LiteralNode(0xDE00, spanStart: 6, spanEnd: 7),
            ],
            spanStart: 0,
            spanEnd: 7,
          ),
        ),
      );

      // 5. \u{D83D}\u{DE00} -> NOT fused
      expect(
        parseRegex(r'\u{D83D}\u{DE00}'),
        equals(
          SequenceNode(
            <RegexNode>[
              const LiteralNode(0xD83D, spanStart: 0, spanEnd: 8),
              const LiteralNode(0xDE00, spanStart: 8, spanEnd: 16),
            ],
            spanStart: 0,
            spanEnd: 16,
          ),
        ),
      );

      // 6. \uD83D\u{DE00} -> NOT fused
      expect(
        parseRegex(r'\uD83D\u{DE00}'),
        equals(
          SequenceNode(
            <RegexNode>[
              const LiteralNode(0xD83D, spanStart: 0, spanEnd: 6),
              const LiteralNode(0xDE00, spanStart: 6, spanEnd: 14),
            ],
            spanStart: 0,
            spanEnd: 14,
          ),
        ),
      );

      // 7. \u{D83D}\uDE00 -> NOT fused
      expect(
        parseRegex(r'\u{D83D}\uDE00'),
        equals(
          SequenceNode(
            <RegexNode>[
              const LiteralNode(0xD83D, spanStart: 0, spanEnd: 8),
              const LiteralNode(0xDE00, spanStart: 8, spanEnd: 14),
            ],
            spanStart: 0,
            spanEnd: 14,
          ),
        ),
      );

      // 8. Double lead: \uD83D\uD83D\uDE00+ -> lone lead + quantified U+1F600
      expect(
        parseRegex(r'\uD83D\uD83D\uDE00+'),
        equals(
          SequenceNode(
            <RegexNode>[
              const LiteralNode(0xD83D, spanStart: 0, spanEnd: 6),
              const QuantifierNode(
                LiteralNode(0x1F600, spanStart: 6, spanEnd: 18),
                min: 1,
                max: null,
                greedy: true,
                spanStart: 6,
                spanEnd: 19,
              ),
            ],
            spanStart: 0,
            spanEnd: 19,
          ),
        ),
      );

      // 9. Braced astral \u{1F600}, leading zeros, 0x0, 0x10FFFF
      expect(
        parseRegex(r'\u{1F600}'),
        equals(const LiteralNode(0x1F600, spanStart: 0, spanEnd: 9)),
      );
      expect(
        parseRegex(r'\u{0000000000000000000001F600}'),
        equals(const LiteralNode(0x1F600, spanStart: 0, spanEnd: 30)),
      );
      expect(
        parseRegex(r'\u{0}'),
        equals(const LiteralNode(0, spanStart: 0, spanEnd: 5)),
      );
      expect(
        parseRegex(r'\u{10FFFF}'),
        equals(const LiteralNode(0x10FFFF, spanStart: 0, spanEnd: 10)),
      );
    });

    test('surrogate fusion inside character classes and ranges', () {
      // Raw astral range
      expect(
        parseRegex('[\uD83D\uDE00-\uD83D\uDE4F]'),
        equals(
          CharClassNode(
            <CharClassItem>[
              const CharClassRange(0x1F600, 0x1F64F, spanStart: 1, spanEnd: 6),
            ],
            negated: false,
            spanStart: 0,
            spanEnd: 7,
          ),
        ),
      );

      // Escaped \uHHHH\uHHHH astral range
      expect(
        parseRegex(r'[\uD83D\uDE00-\uD83D\uDE4F]'),
        equals(
          CharClassNode(
            <CharClassItem>[
              const CharClassRange(0x1F600, 0x1F64F, spanStart: 1, spanEnd: 26),
            ],
            negated: false,
            spanStart: 0,
            spanEnd: 27,
          ),
        ),
      );

      // Mixed raw lead + \uHHHH trail inside [...] does NOT fuse
      expect(
        parseRegex('[\uD83D\\uDE00]'),
        equals(
          CharClassNode(
            <CharClassItem>[
              const CharClassLiteral(0xD83D, spanStart: 1, spanEnd: 2),
              const CharClassLiteral(0xDE00, spanStart: 2, spanEnd: 8),
            ],
            negated: false,
            spanStart: 0,
            spanEnd: 9,
          ),
        ),
      );
    });

    test('unicode: false never fuses surrogates outside group names', () {
      // Raw '😀+' quantifies only trail surrogate U+DE00.
      expect(
        parseRegex('\uD83D\uDE00+', unicode: false),
        equals(
          SequenceNode(
            <RegexNode>[
              const LiteralNode(0xD83D, spanStart: 0, spanEnd: 1),
              const QuantifierNode(
                LiteralNode(0xDE00, spanStart: 1, spanEnd: 2),
                min: 1,
                max: null,
                greedy: true,
                spanStart: 1,
                spanEnd: 3,
              ),
            ],
            spanStart: 0,
            spanEnd: 3,
          ),
        ),
      );

      // \uD83D\uDE00 does not fuse in unicode: false.
      expect(
        parseRegex(r'\uD83D\uDE00', unicode: false),
        equals(
          SequenceNode(
            <RegexNode>[
              const LiteralNode(0xD83D, spanStart: 0, spanEnd: 6),
              const LiteralNode(0xDE00, spanStart: 6, spanEnd: 12),
            ],
            spanStart: 0,
            spanEnd: 12,
          ),
        ),
      );

      // Inside [...], raw surrogate pair stays 2 separate code units.
      expect(
        parseRegex('[\uD83D\uDE00]', unicode: false),
        equals(
          CharClassNode(
            <CharClassItem>[
              const CharClassLiteral(0xD83D, spanStart: 1, spanEnd: 2),
              const CharClassLiteral(0xDE00, spanStart: 2, spanEnd: 3),
            ],
            negated: false,
            spanStart: 0,
            spanEnd: 4,
          ),
        ),
      );
    });
  });

  group('Escapes: unicode: true vs Annex B unicode: false', () {
    test('standard control, null, backspace, and \\cA-\\cZ escapes', () {
      expect(
        parseRegex(r'\t\n\v\f\r\0\cA\cz'),
        equals(
          SequenceNode(
            <RegexNode>[
              const LiteralNode(0x09, spanStart: 0, spanEnd: 2),
              const LiteralNode(0x0A, spanStart: 2, spanEnd: 4),
              const LiteralNode(0x0B, spanStart: 4, spanEnd: 6),
              const LiteralNode(0x0C, spanStart: 6, spanEnd: 8),
              const LiteralNode(0x0D, spanStart: 8, spanEnd: 10),
              const LiteralNode(0x00, spanStart: 10, spanEnd: 12),
              const LiteralNode(0x01, spanStart: 12, spanEnd: 15),
              const LiteralNode(0x1A, spanStart: 15, spanEnd: 18),
            ],
            spanStart: 0,
            spanEnd: 18,
          ),
        ),
      );

      // \0 followed by non-digit is valid NUL + next char.
      expect(
        parseRegex(r'\0a'),
        equals(
          SequenceNode(
            <RegexNode>[
              const LiteralNode(0x00, spanStart: 0, spanEnd: 2),
              const LiteralNode(0x61, spanStart: 2, spanEnd: 3),
            ],
            spanStart: 0,
            spanEnd: 3,
          ),
        ),
      );

      // [\b] is U+0008 backspace, [\0] is U+0000 NUL.
      expect(
        parseRegex(r'[\b\0\t\n\v\f\r\cA\cz]'),
        equals(
          CharClassNode(
            <CharClassItem>[
              const CharClassLiteral(0x08, spanStart: 1, spanEnd: 3),
              const CharClassLiteral(0x00, spanStart: 3, spanEnd: 5),
              const CharClassLiteral(0x09, spanStart: 5, spanEnd: 7),
              const CharClassLiteral(0x0A, spanStart: 7, spanEnd: 9),
              const CharClassLiteral(0x0B, spanStart: 9, spanEnd: 11),
              const CharClassLiteral(0x0C, spanStart: 11, spanEnd: 13),
              const CharClassLiteral(0x0D, spanStart: 13, spanEnd: 15),
              const CharClassLiteral(0x01, spanStart: 15, spanEnd: 18),
              const CharClassLiteral(0x1A, spanStart: 18, spanEnd: 21),
            ],
            negated: false,
            spanStart: 0,
            spanEnd: 22,
          ),
        ),
      );
    });

    test('all 14 SyntaxCharacters + / escaped outside/inside, and \\- rules', () {
      const syntaxAndSlash = r'\^\$\\\.\*\+\?\(\)\[\]\{\}\|\/';
      final outside = parseRegex(syntaxAndSlash) as SequenceNode;
      final inside = parseRegex('[$syntaxAndSlash\\-]') as CharClassNode;
      expect(outside.children.length, 15);
      expect(inside.items.length, 16);
      expect(
        inside.items.last,
        equals(const CharClassLiteral(0x2D, spanStart: 31, spanEnd: 33)),
      );

      // \- outside [...] is valid in unicode: false, rejected in unicode: true.
      expect(
        parseRegex(r'\-', unicode: false),
        equals(const LiteralNode(0x2D, spanStart: 0, spanEnd: 2)),
      );
      _expectParseError(
        r'\-',
        expectedStart: 0,
        expectedEnd: 2,
        expectedText: r'\-',
      );
    });

    test('standalone shorthands wrap with outer negated: false', () {
      const cases = <(String, ShorthandClass)>[
        (r'\d', ShorthandClass.digit),
        (r'\D', ShorthandClass.nonDigit),
        (r'\s', ShorthandClass.whitespace),
        (r'\S', ShorthandClass.nonWhitespace),
        (r'\w', ShorthandClass.word),
        (r'\W', ShorthandClass.nonWord),
      ];
      for (final (pat, kind) in cases) {
        expect(
          parseRegex(pat),
          equals(
            CharClassNode(
              <CharClassItem>[
                CharClassShorthand(kind, spanStart: 0, spanEnd: 2),
              ],
              negated: false,
              spanStart: 0,
              spanEnd: 2,
            ),
          ),
        );
      }
    });

    test('standalone \\p{...} and \\P{...} preserve outer negated: false', () {
      // Standalone \P{L} has outer negated: false, inner negated: true
      // (preserves /iu complement-then-fold semantics for M3).
      expect(
        parseRegex(r'\P{L}'),
        equals(
          CharClassNode(
            <CharClassItem>[
              const CharClassUnicodeProperty(
                'L',
                null,
                negated: true,
                spanStart: 0,
                spanEnd: 5,
              ),
            ],
            negated: false,
            spanStart: 0,
            spanEnd: 5,
          ),
        ),
      );

      // [^\P{L}] has outer negated: true AND inner negated: true.
      expect(
        parseRegex(r'[^\P{L}]'),
        equals(
          CharClassNode(
            <CharClassItem>[
              const CharClassUnicodeProperty(
                'L',
                null,
                negated: true,
                spanStart: 2,
                spanEnd: 7,
              ),
            ],
            negated: true,
            spanStart: 0,
            spanEnd: 8,
          ),
        ),
      );

      // Value-bearing properties: gc=, General_Category=, sc=, Script=, scx=.
      expect(
        parseRegex(r'\p{gc=Lu}'),
        equals(
          CharClassNode(
            <CharClassItem>[
              const CharClassUnicodeProperty(
                'gc',
                'Lu',
                negated: false,
                spanStart: 0,
                spanEnd: 9,
              ),
            ],
            negated: false,
            spanStart: 0,
            spanEnd: 9,
          ),
        ),
      );
      expect(
        parseRegex(r'\p{Script_Extensions=Greek}'),
        equals(
          CharClassNode(
            <CharClassItem>[
              const CharClassUnicodeProperty(
                'Script_Extensions',
                'Greek',
                negated: false,
                spanStart: 0,
                spanEnd: 27,
              ),
            ],
            negated: false,
            spanStart: 0,
            spanEnd: 27,
          ),
        ),
      );
      expect(
        parseRegex(r'\p{space}\p{ASCII}\p{Any}\p{Assigned}'),
        isA<SequenceNode>(),
      );
    });

    test(
      'Annex B \\c backtracking outside and inside [...], plus \\c0-9/_',
      () {
        // Outside [...]: \c+ -> literal '\' + quantified 'c+'
        expect(
          parseRegex(r'\c+', unicode: false),
          equals(
            SequenceNode(
              <RegexNode>[
                const LiteralNode(0x5C, spanStart: 0, spanEnd: 1),
                const QuantifierNode(
                  LiteralNode(0x63, spanStart: 1, spanEnd: 2),
                  min: 1,
                  max: null,
                  greedy: true,
                  spanStart: 1,
                  spanEnd: 3,
                ),
              ],
              spanStart: 0,
              spanEnd: 3,
            ),
          ),
        );

        // Outside [...]: \c0 -> '\', 'c', '0' (0-9/_ only inside [...])
        expect(
          parseRegex(r'\c0', unicode: false),
          equals(
            SequenceNode(
              <RegexNode>[
                const LiteralNode(0x5C, spanStart: 0, spanEnd: 1),
                const LiteralNode(0x63, spanStart: 1, spanEnd: 2),
                const LiteralNode(0x30, spanStart: 2, spanEnd: 3),
              ],
              spanStart: 0,
              spanEnd: 3,
            ),
          ),
        );

        // Outside [...]: \c at EOF -> '\', 'c'
        expect(
          parseRegex(r'\c', unicode: false),
          equals(
            SequenceNode(
              <RegexNode>[
                const LiteralNode(0x5C, spanStart: 0, spanEnd: 1),
                const LiteralNode(0x63, spanStart: 1, spanEnd: 2),
              ],
              spanStart: 0,
              spanEnd: 2,
            ),
          ),
        );

        // Inside [...]: [\c-z] -> '\' + range 'c'-'z'
        expect(
          parseRegex(r'[\c-z]', unicode: false),
          equals(
            CharClassNode(
              <CharClassItem>[
                const CharClassLiteral(0x5C, spanStart: 1, spanEnd: 2),
                const CharClassRange(0x63, 0x7A, spanStart: 2, spanEnd: 5),
              ],
              negated: false,
              spanStart: 0,
              spanEnd: 6,
            ),
          ),
        );

        // Inside [...]: [\c0\c9\c_] -> 0x10, 0x19, 0x1F
        expect(
          parseRegex(r'[\c0\c9\c_]', unicode: false),
          equals(
            CharClassNode(
              <CharClassItem>[
                const CharClassLiteral(0x10, spanStart: 1, spanEnd: 4),
                const CharClassLiteral(0x19, spanStart: 4, spanEnd: 7),
                const CharClassLiteral(0x1F, spanStart: 7, spanEnd: 10),
              ],
              negated: false,
              spanStart: 0,
              spanEnd: 11,
            ),
          ),
        );

        // Inside [...]: [\c] -> '\', 'c'
        expect(
          parseRegex(r'[\c]', unicode: false),
          equals(
            CharClassNode(
              <CharClassItem>[
                const CharClassLiteral(0x5C, spanStart: 1, spanEnd: 2),
                const CharClassLiteral(0x63, spanStart: 2, spanEnd: 3),
              ],
              negated: false,
              spanStart: 0,
              spanEnd: 4,
            ),
          ),
        );

        // Inside [...]: [A-\c] -> range 'A'..'\\' (0x41..0x5C) + literal 'c'
        expect(
          parseRegex(r'[A-\c]', unicode: false),
          equals(
            CharClassNode(
              <CharClassItem>[
                const CharClassRange(0x41, 0x5C, spanStart: 1, spanEnd: 4),
                const CharClassLiteral(0x63, spanStart: 4, spanEnd: 5),
              ],
              negated: false,
              spanStart: 0,
              spanEnd: 6,
            ),
          ),
        );
        expect(() => RegExp(r'[A-\c]', unicode: false), returnsNormally);

        // Inside [...]: [a-\c] -> range 'a' (0x61) .. '\\' (0x5C) out of order
        final outOfOrder = r'[a-\c]';
        _expectParseError(
          outOfOrder,
          unicode: false,
          expectedStart: 1,
          expectedEnd: 4,
          expectedText: r'a-\',
          messageContains: 'range out of order',
        );
        expect(
          () => RegExp(outOfOrder, unicode: false),
          throwsFormatException,
        );
      },
    );

    test('Annex B identity fallbacks in unicode: false', () {
      // \x4G -> 'x', '4', 'G'
      expect(
        parseRegex(r'\x4G', unicode: false),
        equals(
          SequenceNode(
            <RegexNode>[
              const LiteralNode(0x78, spanStart: 0, spanEnd: 2),
              const LiteralNode(0x34, spanStart: 2, spanEnd: 3),
              const LiteralNode(0x47, spanStart: 3, spanEnd: 4),
            ],
            spanStart: 0,
            spanEnd: 4,
          ),
        ),
      );

      // \u{41} -> 'u' repeated 41 times!
      expect(
        parseRegex(r'\u{41}', unicode: false),
        equals(
          const QuantifierNode(
            LiteralNode(0x75, spanStart: 0, spanEnd: 2),
            min: 41,
            max: 41,
            greedy: true,
            spanStart: 0,
            spanEnd: 6,
          ),
        ),
      );

      // \p{L} -> 'p', '{', 'L', '}'
      expect(
        parseRegex(r'\p{L}', unicode: false),
        equals(
          SequenceNode(
            <RegexNode>[
              const LiteralNode(0x70, spanStart: 0, spanEnd: 2),
              const LiteralNode(0x7B, spanStart: 2, spanEnd: 3),
              const LiteralNode(0x4C, spanStart: 3, spanEnd: 4),
              const LiteralNode(0x7D, spanStart: 4, spanEnd: 5),
            ],
            spanStart: 0,
            spanEnd: 5,
          ),
        ),
      );

      // [\B\a\p\q] -> literal B, a, p, q
      expect(
        parseRegex(r'[\B\a\p\q]', unicode: false),
        equals(
          CharClassNode(
            <CharClassItem>[
              const CharClassLiteral(0x42, spanStart: 1, spanEnd: 3),
              const CharClassLiteral(0x61, spanStart: 3, spanEnd: 5),
              const CharClassLiteral(0x70, spanStart: 5, spanEnd: 7),
              const CharClassLiteral(0x71, spanStart: 7, spanEnd: 9),
            ],
            negated: false,
            spanStart: 0,
            spanEnd: 10,
          ),
        ),
      );
    });

    test(
      'deferred \\k validation in unicode: false vs strict in unicode: true',
      () {
        // Without named captures in unicode: false -> literal 'k'.
        expect(
          parseRegex(r'\k', unicode: false),
          equals(const LiteralNode(0x6B, spanStart: 0, spanEnd: 2)),
        );
        expect(
          parseRegex(r'[\k]', unicode: false),
          equals(
            CharClassNode(
              <CharClassItem>[
                const CharClassLiteral(0x6B, spanStart: 1, spanEnd: 3),
              ],
              negated: false,
              spanStart: 0,
              spanEnd: 4,
            ),
          ),
        );
        expect(
          parseRegex(r'[\k<a>]', unicode: false),
          isA<CharClassNode>(),
        );

        // With a forward or preceding named capture -> error at \k!
        _expectParseError(
          r'\k(?<a>x)',
          unicode: false,
          expectedStart: 0,
          expectedEnd: 2,
          expectedText: r'\k',
        );
        _expectParseError(
          r'[\k](?<a>x)',
          unicode: false,
          expectedStart: 1,
          expectedEnd: 3,
          expectedText: r'\k',
        );
        _expectParseError(
          r'(?<a>x)\k',
          unicode: false,
          expectedStart: 7,
          expectedEnd: 9,
          expectedText: r'\k',
        );
        _expectParseError(
          r'(?<a>x)[\k]',
          unicode: false,
          expectedStart: 8,
          expectedEnd: 10,
          expectedText: r'\k',
        );

        // Annex B (unicode: false): \k<name> is identity escape 'k' + '<name>'
        // when the pattern defines zero named capture groups, and rejected when
        // any named capture group exists; unicode: true always rejects \k<name>.
        final annexBK = parseRegex(r'\k<foo>', unicode: false);
        expect(annexBK, isA<SequenceNode>());
        _expectParseError(
          r'(?<a>x)\k<foo>',
          unicode: false,
          expectedStart: 7,
          expectedEnd: 14,
          expectedText: r'\k<foo>',
          messageContains: 'backreference',
        );
        _expectParseError(
          r'\k<foo>',
          unicode: true,
          expectedStart: 0,
          expectedEnd: 7,
          expectedText: r'\k<foo>',
          messageContains: 'backreference',
        );
      },
    );
  });

  group('Character classes, ranges & Candidate 1 v-flag handling', () {
    test('empty character classes [] and [^]', () {
      expect(
        parseRegex('[]'),
        equals(
          CharClassNode(
            <CharClassItem>[],
            negated: false,
            spanStart: 0,
            spanEnd: 2,
          ),
        ),
      );
      expect(
        parseRegex('[^]'),
        equals(
          CharClassNode(
            <CharClassItem>[],
            negated: true,
            spanStart: 0,
            spanEnd: 3,
          ),
        ),
      );
    });

    test('hyphen chaining and boundary positions', () {
      // [-] -> literal '-'
      expect(
        parseRegex('[-]'),
        equals(
          CharClassNode(
            <CharClassItem>[
              const CharClassLiteral(0x2D, spanStart: 1, spanEnd: 2),
            ],
            negated: false,
            spanStart: 0,
            spanEnd: 3,
          ),
        ),
      );
      // [^-] -> negated literal '-'
      expect(
        parseRegex('[^-]'),
        equals(
          CharClassNode(
            <CharClassItem>[
              const CharClassLiteral(0x2D, spanStart: 2, spanEnd: 3),
            ],
            negated: true,
            spanStart: 0,
            spanEnd: 4,
          ),
        ),
      );
      // [--] -> two literal '-'s
      expect(
        parseRegex('[--]'),
        equals(
          CharClassNode(
            <CharClassItem>[
              const CharClassLiteral(0x2D, spanStart: 1, spanEnd: 2),
              const CharClassLiteral(0x2D, spanStart: 2, spanEnd: 3),
            ],
            negated: false,
            spanStart: 0,
            spanEnd: 4,
          ),
        ),
      );
      // [---] -> range '-'..'-'
      expect(
        parseRegex('[---]'),
        equals(
          CharClassNode(
            <CharClassItem>[
              const CharClassRange(0x2D, 0x2D, spanStart: 1, spanEnd: 4),
            ],
            negated: false,
            spanStart: 0,
            spanEnd: 5,
          ),
        ),
      );
      // [--a] -> range '-'..'a'
      expect(
        parseRegex('[--a]'),
        equals(
          CharClassNode(
            <CharClassItem>[
              const CharClassRange(0x2D, 0x61, spanStart: 1, spanEnd: 4),
            ],
            negated: false,
            spanStart: 0,
            spanEnd: 5,
          ),
        ),
      );
      // [a-c-e] -> range 'a'..'c', literal '-', literal 'e'
      expect(
        parseRegex('[a-c-e]'),
        equals(
          CharClassNode(
            <CharClassItem>[
              const CharClassRange(0x61, 0x63, spanStart: 1, spanEnd: 4),
              const CharClassLiteral(0x2D, spanStart: 4, spanEnd: 5),
              const CharClassLiteral(0x65, spanStart: 5, spanEnd: 6),
            ],
            negated: false,
            spanStart: 0,
            spanEnd: 7,
          ),
        ),
      );
      // [a-b--c] -> range 'a'..'b', range '-'..'c'
      expect(
        parseRegex('[a-b--c]'),
        equals(
          CharClassNode(
            <CharClassItem>[
              const CharClassRange(0x61, 0x62, spanStart: 1, spanEnd: 4),
              const CharClassRange(0x2D, 0x63, spanStart: 4, spanEnd: 7),
            ],
            negated: false,
            spanStart: 0,
            spanEnd: 8,
          ),
        ),
      );
    });

    test('out-of-order ranges rejected even with caseSensitive: false', () {
      _expectParseError(
        '[a-Z]',
        caseSensitive: false,
        expectedStart: 1,
        expectedEnd: 4,
        expectedText: 'a-Z',
        messageContains: 'out of order',
      );
      _expectParseError(
        '[a--]',
        expectedStart: 1,
        expectedEnd: 4,
        expectedText: 'a--',
        messageContains: 'out of order',
      );
      _expectParseError(
        '[a--b]',
        expectedStart: 1,
        expectedEnd: 4,
        expectedText: 'a--',
        messageContains: 'out of order',
      );
    });

    test(
      'Annex B class-escape range consumes RHS without starting next range',
      () {
        // [\d-a-z] -> \d, '-', 'a', '-', 'z' (NOT a-z!)
        expect(
          parseRegex(r'[\d-a-z]', unicode: false),
          equals(
            CharClassNode(
              <CharClassItem>[
                const CharClassShorthand(
                  ShorthandClass.digit,
                  spanStart: 1,
                  spanEnd: 3,
                ),
                const CharClassLiteral(0x2D, spanStart: 3, spanEnd: 4),
                const CharClassLiteral(0x61, spanStart: 4, spanEnd: 5),
                const CharClassLiteral(0x2D, spanStart: 5, spanEnd: 6),
                const CharClassLiteral(0x7A, spanStart: 6, spanEnd: 7),
              ],
              negated: false,
              spanStart: 0,
              spanEnd: 8,
            ),
          ),
        );

        // [a-\d-z] -> 'a', '-', \d, '-', 'z'
        expect(
          parseRegex(r'[a-\d-z]', unicode: false),
          equals(
            CharClassNode(
              <CharClassItem>[
                const CharClassLiteral(0x61, spanStart: 1, spanEnd: 2),
                const CharClassLiteral(0x2D, spanStart: 2, spanEnd: 3),
                const CharClassShorthand(
                  ShorthandClass.digit,
                  spanStart: 3,
                  spanEnd: 5,
                ),
                const CharClassLiteral(0x2D, spanStart: 5, spanEnd: 6),
                const CharClassLiteral(0x7A, spanStart: 6, spanEnd: 7),
              ],
              negated: false,
              spanStart: 0,
              spanEnd: 8,
            ),
          ),
        );
      },
    );

    test(
      'Candidate 1: preserves valid u-mode classes and rejects v-flag forms',
      () {
        // Valid u-mode classes preserved:
        for (final valid in const <String>[
          '[&]',
          '[&&]',
          '[a&&b]',
          r'[\p{L}&&\p{ASCII}]',
          '[[]',
          '[[a]',
          '[!--b]',
        ]) {
          final ast = parseRegex(valid);
          expect(ast, isA<CharClassNode>(), reason: 'should accept "$valid"');
          // Cross-check with live Dart RegExp u-mode:
          expect(() => RegExp(valid, unicode: true), returnsNormally);
        }

        // Rejected nested v-flag classes (all mention v-flag / nested classes):
        for (final (pat, pos) in const <(String, int)>[
          ('[[a-z]--[e]]', 11),
          ('[[a-z]&&[a-f]]', 13),
          (r'[[\p{L}]--[a]]', 13),
          ('[a&&[b]]', 7),
          ('[[a]]', 4),
          ('[!--[b]]', 7),
        ]) {
          _expectParseError(
            pat,
            expectedStart: pos,
            expectedEnd: pos + 1,
            expectedText: ']',
            messageContains: 'v-flag',
          );
        }

        // Rejected [\p{L}--[a-z]], [a--[b]], [\q{...}], and all 7 string props:
        _expectParseError(
          r'[\p{L}--[a-z]]',
          expectedStart: 1,
          expectedEnd: 8,
          expectedText: r'\p{L}--',
        );
        _expectParseError(
          '[a--[b]]',
          expectedStart: 1,
          expectedEnd: 4,
          expectedText: 'a--',
        );
        _expectParseError(
          r'[\q{ab}]',
          expectedStart: 1,
          expectedEnd: 7,
          expectedText: r'\q{ab}',
          messageContains: 'v-flag',
        );
        _expectParseError(
          r'[\q{ab]',
          expectedStart: 1,
          expectedEnd: 4,
          expectedText: r'\q{',
          messageContains: 'v-flag',
        );

        for (final prop in const <String>[
          'Basic_Emoji',
          'Emoji_Keycap_Sequence',
          'RGI_Emoji_Modifier_Sequence',
          'RGI_Emoji_Flag_Sequence',
          'RGI_Emoji_Tag_Sequence',
          'RGI_Emoji_ZWJ_Sequence',
          'RGI_Emoji',
        ]) {
          final pat = '\\p{$prop}';
          _expectParseError(
            pat,
            expectedStart: 0,
            expectedEnd: pat.length,
            expectedText: pat,
            messageContains: 'v-flag',
          );
        }
        _expectParseError(
          r'\P{RGI_Emoji}',
          expectedStart: 0,
          expectedEnd: 13,
          expectedText: r'\P{RGI_Emoji}',
          messageContains: 'v-flag',
        );
      },
    );
  });

  group('Quantifiers, maxRepeat, overflow safety & Annex B braces', () {
    test('greedy and reluctant standard and brace quantifiers', () {
      expect(
        parseRegex('a*'),
        equals(
          const QuantifierNode(
            LiteralNode(0x61, spanStart: 0, spanEnd: 1),
            min: 0,
            max: null,
            greedy: true,
            spanStart: 0,
            spanEnd: 2,
          ),
        ),
      );
      expect(
        parseRegex('a*?'),
        equals(
          const QuantifierNode(
            LiteralNode(0x61, spanStart: 0, spanEnd: 1),
            min: 0,
            max: null,
            greedy: false,
            spanStart: 0,
            spanEnd: 3,
          ),
        ),
      );
      expect(
        parseRegex('a+?'),
        equals(
          const QuantifierNode(
            LiteralNode(0x61, spanStart: 0, spanEnd: 1),
            min: 1,
            max: null,
            greedy: false,
            spanStart: 0,
            spanEnd: 3,
          ),
        ),
      );
      expect(
        parseRegex('a??'),
        equals(
          const QuantifierNode(
            LiteralNode(0x61, spanStart: 0, spanEnd: 1),
            min: 0,
            max: 1,
            greedy: false,
            spanStart: 0,
            spanEnd: 3,
          ),
        ),
      );
      expect(
        parseRegex('a{3}'),
        equals(
          const QuantifierNode(
            LiteralNode(0x61, spanStart: 0, spanEnd: 1),
            min: 3,
            max: 3,
            greedy: true,
            spanStart: 0,
            spanEnd: 4,
          ),
        ),
      );
      expect(
        parseRegex('a{3,}?'),
        equals(
          const QuantifierNode(
            LiteralNode(0x61, spanStart: 0, spanEnd: 1),
            min: 3,
            max: null,
            greedy: false,
            spanStart: 0,
            spanEnd: 6,
          ),
        ),
      );
      expect(
        parseRegex('a{2,5}?'),
        equals(
          const QuantifierNode(
            LiteralNode(0x61, spanStart: 0, spanEnd: 1),
            min: 2,
            max: 5,
            greedy: false,
            spanStart: 0,
            spanEnd: 7,
          ),
        ),
      );
    });

    test('leading zeros, overflow safety, and min > max before maxRepeat', () {
      expect(
        parseRegex('a{000000000000000000000005}'),
        equals(
          const QuantifierNode(
            LiteralNode(0x61, spanStart: 0, spanEnd: 1),
            min: 5,
            max: 5,
            greedy: true,
            spanStart: 0,
            spanEnd: 27,
          ),
        ),
      );
      expect(
        parseRegex('a{00000000000000000000,00000000000000000000}'),
        equals(
          const QuantifierNode(
            LiteralNode(0x61, spanStart: 0, spanEnd: 1),
            min: 0,
            max: 0,
            greedy: true,
            spanStart: 0,
            spanEnd: 44,
          ),
        ),
      );

      // min > max is checked BEFORE maxRepeat even on 25-digit numbers!
      _expectParseError(
        'a{99999999999999999999999,1}',
        expectedStart: 1,
        expectedEnd: 28,
        expectedText: '{99999999999999999999999,1}',
        messageContains: 'out of order',
      );

      // Custom maxRepeat: 0
      expect(parseRegex('a{0}', maxRepeat: 0), isA<QuantifierNode>());
      expect(parseRegex('a{0,}', maxRepeat: 0), isA<QuantifierNode>());
      expect(parseRegex('a{0,0}', maxRepeat: 0), isA<QuantifierNode>());
      _expectParseError(
        'a{1}',
        maxRepeat: 0,
        expectedStart: 1,
        expectedEnd: 4,
        expectedText: '{1}',
        messageContains: 'maxRepeat',
      );
      _expectParseError(
        'a{0,1}',
        maxRepeat: 0,
        expectedStart: 1,
        expectedEnd: 6,
        expectedText: '{0,1}',
        messageContains: 'maxRepeat',
      );

      // Signed 64-bit max overflow check: must not wrap around!
      _expectParseError(
        'a{9223372036854775808}',
        maxRepeat: 0x7FFFFFFFFFFFFFFF,
        expectedStart: 1,
        expectedEnd: 22,
        expectedText: '{9223372036854775808}',
        messageContains: 'maxRepeat',
      );

      // Negative maxRepeat throws RangeError.
      expect(() => parseRegex('a', maxRepeat: -1), throwsRangeError);
    });

    test('(?:^)+ is quantifiable while direct ^* is rejected', () {
      expect(
        parseRegex('(?:^)+'),
        equals(
          const QuantifierNode(
            AssertionNode(AssertionKind.startOfInput, spanStart: 3, spanEnd: 4),
            min: 1,
            max: null,
            greedy: true,
            spanStart: 0,
            spanEnd: 6,
          ),
        ),
      );
      _expectParseError(
        '^*',
        expectedStart: 1,
        expectedEnd: 2,
        expectedText: '*',
        messageContains: 'Nothing to repeat',
      );
      _expectParseError(
        r'\b{1}',
        expectedStart: 2,
        expectedEnd: 5,
        expectedText: '{1}',
        messageContains: 'Nothing to repeat',
      );
    });

    test('Annex B malformed braces and lone brackets in unicode: false', () {
      // a{,2}? -> 'a', '{', ',', '2', '}'?
      expect(
        parseRegex('a{,2}?', unicode: false),
        equals(
          SequenceNode(
            <RegexNode>[
              const LiteralNode(0x61, spanStart: 0, spanEnd: 1),
              const LiteralNode(0x7B, spanStart: 1, spanEnd: 2),
              const LiteralNode(0x2C, spanStart: 2, spanEnd: 3),
              const LiteralNode(0x32, spanStart: 3, spanEnd: 4),
              const QuantifierNode(
                LiteralNode(0x7D, spanStart: 4, spanEnd: 5),
                min: 0,
                max: 1,
                greedy: true,
                spanStart: 4,
                spanEnd: 6,
              ),
            ],
            spanStart: 0,
            spanEnd: 6,
          ),
        ),
      );

      // ^{,2} -> ^, '{', ',', '2', '}'
      expect(parseRegex('^{,2}', unicode: false), isA<SequenceNode>());

      // ]+, }+, {+ -> quantified literal brackets
      expect(
        parseRegex(']+', unicode: false),
        equals(
          const QuantifierNode(
            LiteralNode(0x5D, spanStart: 0, spanEnd: 1),
            min: 1,
            max: null,
            greedy: true,
            spanStart: 0,
            spanEnd: 2,
          ),
        ),
      );
      expect(
        parseRegex('}+', unicode: false),
        equals(
          const QuantifierNode(
            LiteralNode(0x7D, spanStart: 0, spanEnd: 1),
            min: 1,
            max: null,
            greedy: true,
            spanStart: 0,
            spanEnd: 2,
          ),
        ),
      );
      expect(
        parseRegex('{+', unicode: false),
        equals(
          const QuantifierNode(
            LiteralNode(0x7B, spanStart: 0, spanEnd: 1),
            min: 1,
            max: null,
            greedy: true,
            spanStart: 0,
            spanEnd: 2,
          ),
        ),
      );
    });
  });

  group('Groups, captures, Unicode 17.0 names & nesting guard', () {
    test('non-capturing group unwrapping preserves outer spans', () {
      expect(
        parseRegex('(?:a)+'),
        equals(
          const QuantifierNode(
            LiteralNode(0x61, spanStart: 3, spanEnd: 4),
            min: 1,
            max: null,
            greedy: true,
            spanStart: 0,
            spanEnd: 6,
          ),
        ),
      );
      expect(
        parseRegex('(?:a)b'),
        equals(
          SequenceNode(
            <RegexNode>[
              const LiteralNode(0x61, spanStart: 3, spanEnd: 4),
              const LiteralNode(0x62, spanStart: 5, spanEnd: 6),
            ],
            spanStart: 0,
            spanEnd: 6,
          ),
        ),
      );
      expect(
        parseRegex('(?:)'),
        equals(const EmptyNode(spanStart: 3, spanEnd: 3)),
      );
    });

    test('preorder 1-based capture numbering including inside lookahead', () {
      final ast =
          parseRegex(r'(?<first>a(b))|(c)(?=(?<la>d)(e))') as AlternationNode;
      final alt0 = ast.alternatives[0] as CaptureNode;
      expect(alt0.index, 1);
      expect(alt0.name, 'first');
      final innerSeq = alt0.body as SequenceNode;
      final innerCap = innerSeq.children[1] as CaptureNode;
      expect(innerCap.index, 2);
      expect(innerCap.name, isNull);

      final alt1 = ast.alternatives[1] as SequenceNode;
      final cap3 = alt1.children[0] as CaptureNode;
      expect(cap3.index, 3);
      final la = alt1.children[1] as LookaheadNode;
      final laSeq = la.body as SequenceNode;
      final cap4 = laSeq.children[0] as CaptureNode;
      final cap5 = laSeq.children[1] as CaptureNode;
      expect(cap4.index, 4);
      expect(cap4.name, 'la');
      expect(cap5.index, 5);
      expect(cap5.name, isNull);
    });

    test(
      'Unicode 17.0 capture group names parse in [+UnicodeMode] in both modes',
      () {
        for (final unicode in const <bool>[true, false]) {
          // $, _, ZWNJ, ZWJ
          final basic =
              parseRegex(r'(?<$_1\u200C\u200D>x)', unicode: unicode)
                  as CaptureNode;
          expect(
            basic.name,
            r'$_1'
            '\u200C\u200D',
          );

          // Unicode 17.0 Sidetic U+10940 via raw, \uHHHH\uHHHH, and \u{...}
          const sidetic = '\uD802\uDD40';
          expect(
            (parseRegex('(?<$sidetic>x)', unicode: unicode) as CaptureNode)
                .name,
            sidetic,
          );
          expect(
            (parseRegex(r'(?<\uD802\uDD40>x)', unicode: unicode) as CaptureNode)
                .name,
            sidetic,
          );
          expect(
            (parseRegex(r'(?<\u{10940}>x)', unicode: unicode) as CaptureNode)
                .name,
            sidetic,
          );

          // Unicode 17.0 Tai Yo U+1E6C0 via \u{1E6C0}
          expect(
            (parseRegex(r'(?<\u{1E6C0}>x)', unicode: unicode) as CaptureNode)
                .name,
            String.fromCharCode(0x1E6C0),
          );

          // Mixed \uD802\u{DD40} does NOT fuse -> invalid surrogate in group name!
          _expectParseError(
            r'(?<\uD802\u{DD40}>x)',
            unicode: unicode,
            expectedStart: 3,
            expectedEnd: 9,
            expectedText: r'\uD802',
          );

          // ZWNJ cannot be the first character of a group name.
          _expectParseError(
            r'(?<\u200C>x)',
            unicode: unicode,
            expectedStart: 3,
            expectedEnd: 9,
            expectedText: r'\u200C',
          );
        }
      },
    );

    test('duplicate decoded capture group names rejected everywhere', () {
      _expectParseError(
        '(?<a>x)(?<a>y)',
        expectedStart: 10,
        expectedEnd: 11,
        expectedText: 'a',
        messageContains: 'Duplicate',
      );
      _expectParseError(
        r'(?<a>x)|(?<\u0061>y)',
        expectedStart: 11,
        expectedEnd: 17,
        expectedText: r'\u0061',
        messageContains: 'Duplicate',
      );
      _expectParseError(
        '(?<\uD802\uDD40>x)(?<\\u{10940}>y)',
        expectedStart: 11,
        expectedEnd: 20,
        expectedText: r'\u{10940}',
        messageContains: 'Duplicate',
      );
      _expectParseError(
        '(?<a>x)(?=(?<a>y))',
        expectedStart: 13,
        expectedEnd: 14,
        expectedText: 'a',
        messageContains: 'Duplicate',
      );
    });

    test(
      'nesting depth 1024 succeeds and 1025 throws SourceSpanFormatException',
      () {
        final depth1024 = '${'(' * 1024}a${')' * 1024}';
        expect(parseRegex(depth1024), isA<CaptureNode>());

        final depth1025 = '${'(' * 1025}a${')' * 1025}';
        _expectParseError(
          depth1025,
          expectedStart: 1024,
          expectedEnd: 1025,
          expectedText: '(',
          messageContains: 'depth',
        );
      },
    );
  });

  group('Trailing positive lookahead validation', () {
    test('allows all valid trailing positive lookahead positions', () {
      for (final pat in const <String>[
        'a(?=b)',
        '(?=b)',
        '(?=)',
        'a(?=)',
        'a(?=b)|c(?=d)',
        'a|b(?=c)',
        '(?:a(?=b))',
        '(?:a(?=b)|c(?=d))',
        'x(?:a(?=b)|c(?=d))',
        '(a)(?=b)',
        'a(?=(?<g>b+))',
        r'a(?=b$)',
        r'a(?=\b)',
        'a(?=b|c)',
        'a(?:(?=b)|c)',
      ]) {
        final ast = parseRegex(pat);
        _verifySpanInvariants(ast, pat.length);
      }

      // Explicit AST checks for empty positive lookaheads (?=) and a(?=).
      expect(
        parseRegex('(?=)', unicode: true),
        equals(
          const LookaheadNode(
            EmptyNode(spanStart: 3, spanEnd: 3),
            spanStart: 0,
            spanEnd: 4,
          ),
        ),
      );
      expect(
        parseRegex('a(?=)', unicode: true),
        equals(
          SequenceNode(
            <RegexNode>[
              const LiteralNode(0x61, spanStart: 0, spanEnd: 1),
              const LookaheadNode(
                EmptyNode(spanStart: 4, spanEnd: 4),
                spanStart: 1,
                spanEnd: 5,
              ),
            ],
            spanStart: 0,
            spanEnd: 5,
          ),
        ),
      );
    });

    test(
      'rejects all non-trailing, nested, quantified, or capture-wrapped lookaheads',
      () {
        const rejected = <(String, int, int, String, String)>[
          ('a(?=b)c', 1, 6, '(?=b)', 'only allowed at the end'),
          ('(?=a)b', 0, 5, '(?=a)', 'only allowed at the end'),
          ('a(?=b)(?:)', 1, 6, '(?=b)', 'only allowed at the end'),
          ('a(?=b)(?=c)', 1, 6, '(?=b)', 'only allowed at the end'),
          ('(?=(?=a))', 3, 8, '(?=a)', 'Nested lookahead'),
          ('a(?=b(?=c))', 5, 10, '(?=c)', 'Nested lookahead'),
          ('a(?=(?:b(?=c)))', 8, 13, '(?=c)', 'Nested lookahead'),
          (r'a(?=b)$', 1, 6, '(?=b)', 'only allowed at the end'),
          ('(?:a(?=b))+', 4, 9, '(?=b)', 'only allowed at the end'),
          ('(?:(?=a))+', 3, 8, '(?=a)', 'only allowed at the end'),
          ('(?:a(?=b))c', 4, 9, '(?=b)', 'only allowed at the end'),
          ('a(?:(?=b)|c)d', 4, 9, '(?=b)', 'only allowed at the end'),
          ('(a(?=b))', 2, 7, '(?=b)', 'only allowed at the end'),
          ('(a(?=b)|c(?=d))', 2, 7, '(?=b)', 'only allowed at the end'),
          ('(?=a)*', 5, 6, '*', 'cannot be quantified'),
          ('(?=a){1,2}?', 5, 11, '{1,2}?', 'cannot be quantified'),
        ];
        for (final (pat, start, end, text, msg) in rejected) {
          _expectParseError(
            pat,
            expectedStart: start,
            expectedEnd: end,
            expectedText: text,
            messageContains: msg,
          );
        }
      },
    );
  });

  group('All 27 SourceSpanFormatException error-span categories', () {
    test('#1 trailing backslash at EOF (both modes)', () {
      for (final u in const <bool>[true, false]) {
        _expectParseError(
          r'abc\',
          unicode: u,
          expectedStart: 3,
          expectedEnd: 4,
          expectedText: r'\',
        );
      }
    });

    test('#2 octal / decimal escape \\0d (both modes)', () {
      for (final u in const <bool>[true, false]) {
        _expectParseError(
          r'a\07b',
          unicode: u,
          expectedStart: 1,
          expectedEnd: 4,
          expectedText: r'\07',
        );
        _expectParseError(
          r'[\00]',
          unicode: u,
          expectedStart: 1,
          expectedEnd: 4,
          expectedText: r'\00',
        );
      }
    });

    test('#3 numbered backreference / octal \\[1-9]\\d* (both modes)', () {
      for (final u in const <bool>[true, false]) {
        _expectParseError(
          r'(a)\1',
          unicode: u,
          expectedStart: 3,
          expectedEnd: 5,
          expectedText: r'\1',
        );
        _expectParseError(
          r'\10',
          unicode: u,
          expectedStart: 0,
          expectedEnd: 3,
          expectedText: r'\10',
        );
        _expectParseError(
          r'[\1]',
          unicode: u,
          expectedStart: 1,
          expectedEnd: 3,
          expectedText: r'\1',
        );
      }
    });

    test('#4 named backreference \\k<name> (both modes)', () {
      for (final u in const <bool>[true, false]) {
        _expectParseError(
          r'(?<a>x)\k<a>',
          unicode: u,
          expectedStart: 7,
          expectedEnd: 12,
          expectedText: r'\k<a>',
        );
        _expectParseError(
          r'(?<a>x)\k<unclosed',
          unicode: u,
          expectedStart: 7,
          expectedEnd: 18,
          expectedText: r'\k<unclosed',
        );
      }
      _expectParseError(
        r'\k<unclosed',
        unicode: true,
        expectedStart: 0,
        expectedEnd: 11,
        expectedText: r'\k<unclosed',
      );
      expect(parseRegex(r'\k<unclosed', unicode: false), isA<SequenceNode>());
    });

    test('#5 bare / invalid \\k', () {
      _expectParseError(
        r'\k',
        expectedStart: 0,
        expectedEnd: 2,
        expectedText: r'\k',
      );
      _expectParseError(
        r'[\k]',
        expectedStart: 1,
        expectedEnd: 3,
        expectedText: r'\k',
      );
      _expectParseError(
        r'(?<a>x)\k',
        unicode: false,
        expectedStart: 7,
        expectedEnd: 9,
        expectedText: r'\k',
      );
    });

    test(
      '#6 invalid identity escape (unicode: true, incl. full surrogate pair)',
      () {
        _expectParseError(
          r'\a',
          expectedStart: 0,
          expectedEnd: 2,
          expectedText: r'\a',
        );
        _expectParseError(
          r'\-',
          expectedStart: 0,
          expectedEnd: 2,
          expectedText: r'\-',
        );
        _expectParseError(
          r'[\B]',
          expectedStart: 1,
          expectedEnd: 3,
          expectedText: r'\B',
        );
        _expectParseError(
          '\\\uD83D\uDE00',
          expectedStart: 0,
          expectedEnd: 3,
          expectedText: '\\\uD83D\uDE00',
        );
        _expectParseError(
          '[\\\uD83D\uDE00]',
          expectedStart: 1,
          expectedEnd: 4,
          expectedText: '\\\uD83D\uDE00',
        );
      },
    );

    test('#7 invalid \\c escape (unicode: true)', () {
      _expectParseError(
        r'\c0',
        expectedStart: 0,
        expectedEnd: 3,
        expectedText: r'\c0',
      );
      _expectParseError(
        r'\c',
        expectedStart: 0,
        expectedEnd: 2,
        expectedText: r'\c',
      );
      _expectParseError(
        r'[\c]',
        expectedStart: 1,
        expectedEnd: 3,
        expectedText: r'\c',
      );
      _expectParseError(
        r'[\c0]',
        expectedStart: 1,
        expectedEnd: 4,
        expectedText: r'\c0',
      );
    });

    test('#8 invalid \\xHH escape (unicode: true)', () {
      _expectParseError(
        r'\x',
        expectedStart: 0,
        expectedEnd: 2,
        expectedText: r'\x',
      );
      _expectParseError(
        r'\x4',
        expectedStart: 0,
        expectedEnd: 3,
        expectedText: r'\x4',
      );
      _expectParseError(
        r'\x4G',
        expectedStart: 0,
        expectedEnd: 4,
        expectedText: r'\x4G',
      );
      _expectParseError(
        r'[\x]',
        expectedStart: 1,
        expectedEnd: 3,
        expectedText: r'\x',
      );
      _expectParseError(
        r'[\x4]',
        expectedStart: 1,
        expectedEnd: 4,
        expectedText: r'\x4',
      );
    });

    test('#9 invalid \\uHHHH / \\u{...} escape', () {
      _expectParseError(
        r'\u12',
        expectedStart: 0,
        expectedEnd: 4,
        expectedText: r'\u12',
      );
      _expectParseError(
        r'\u{}',
        expectedStart: 0,
        expectedEnd: 4,
        expectedText: r'\u{}',
      );
      _expectParseError(
        r'\u{110000}',
        expectedStart: 0,
        expectedEnd: 10,
        expectedText: r'\u{110000}',
      );
      _expectParseError(
        r'\u{41',
        expectedStart: 0,
        expectedEnd: 5,
        expectedText: r'\u{41',
      );
      _expectParseError(
        r'\u{41G}',
        expectedStart: 0,
        expectedEnd: 7,
        expectedText: r'\u{41G}',
      );
      _expectParseError(
        r'[\u{41]',
        expectedStart: 1,
        expectedEnd: 6,
        expectedText: r'\u{41',
      );
      // Also rejected inside (?<name>...) when unicode: false!
      _expectParseError(
        r'(?<\u12>a)',
        unicode: false,
        expectedStart: 3,
        expectedEnd: 7,
        expectedText: r'\u12',
      );
    });

    test('#10 malformed / unknown / string \\p{...} / \\P{...}', () {
      _expectParseError(
        r'\p',
        expectedStart: 0,
        expectedEnd: 2,
        expectedText: r'\p',
      );
      _expectParseError(
        r'\p{L',
        expectedStart: 0,
        expectedEnd: 4,
        expectedText: r'\p{L',
      );
      _expectParseError(
        r'\p{}',
        expectedStart: 0,
        expectedEnd: 4,
        expectedText: r'\p{}',
      );
      _expectParseError(
        r'\p{=}',
        expectedStart: 0,
        expectedEnd: 5,
        expectedText: r'\p{=}',
      );
      _expectParseError(
        r'\p{gc=L=M}',
        expectedStart: 0,
        expectedEnd: 10,
        expectedText: r'\p{gc=L=M}',
      );
      _expectParseError(
        r'\p{CWKCF}',
        expectedStart: 0,
        expectedEnd: 9,
        expectedText: r'\p{CWKCF}',
      );
      _expectParseError(
        r'\p{sc=Hrkt}',
        expectedStart: 0,
        expectedEnd: 11,
        expectedText: r'\p{sc=Hrkt}',
      );
      _expectParseError(
        r'\p{Basic_Emoji}',
        expectedStart: 0,
        expectedEnd: 15,
        expectedText: r'\p{Basic_Emoji}',
      );
    });

    test('#11 v-flag string literal [\\q{...}]', () {
      _expectParseError(
        r'[\q{ab}]',
        expectedStart: 1,
        expectedEnd: 7,
        expectedText: r'\q{ab}',
      );
    });

    test('#12 unterminated character class (both modes)', () {
      for (final u in const <bool>[true, false]) {
        _expectParseError(
          'a[bc',
          unicode: u,
          expectedStart: 1,
          expectedEnd: 4,
          expectedText: '[bc',
        );
        _expectParseError(
          r'a[\',
          unicode: u,
          expectedStart: 1,
          expectedEnd: 3,
          expectedText: r'[\',
        );
      }
    });

    test('#13 character class range out of order (both modes)', () {
      for (final u in const <bool>[true, false]) {
        _expectParseError(
          '[z-a]',
          unicode: u,
          expectedStart: 1,
          expectedEnd: 4,
          expectedText: 'z-a',
        );
        _expectParseError(
          '[a--]',
          unicode: u,
          expectedStart: 1,
          expectedEnd: 4,
          expectedText: 'a--',
        );
      }
    });

    test('#14 class escape used as range endpoint (unicode: true)', () {
      _expectParseError(
        r'[\d-a]',
        expectedStart: 1,
        expectedEnd: 5,
        expectedText: r'\d-a',
      );
      _expectParseError(
        r'[a-\w]',
        expectedStart: 1,
        expectedEnd: 5,
        expectedText: r'a-\w',
      );
      _expectParseError(
        r'[\p{L}-a]',
        expectedStart: 1,
        expectedEnd: 8,
        expectedText: r'\p{L}-a',
      );
    });

    test('#15 lone ] including nested v-flag class (unicode: true)', () {
      _expectParseError(
        'a]',
        expectedStart: 1,
        expectedEnd: 2,
        expectedText: ']',
      );
      _expectParseError(
        '[[a-z]--[e]]',
        expectedStart: 11,
        expectedEnd: 12,
        expectedText: ']',
      );
    });

    test('#16 lone } or incomplete { quantifier (unicode: true)', () {
      _expectParseError(
        'a}',
        expectedStart: 1,
        expectedEnd: 2,
        expectedText: '}',
      );
      _expectParseError(
        'a{,2}',
        expectedStart: 1,
        expectedEnd: 5,
        expectedText: '{,2}',
      );
      _expectParseError(
        'a{1,2',
        expectedStart: 1,
        expectedEnd: 5,
        expectedText: '{1,2',
      );
      _expectParseError(
        '{abc',
        expectedStart: 0,
        expectedEnd: 1,
        expectedText: '{',
      );
    });

    test(
      '#17 nothing to repeat / double quantifier / quantified assertion',
      () {
        for (final u in const <bool>[true, false]) {
          _expectParseError(
            '*a',
            unicode: u,
            expectedStart: 0,
            expectedEnd: 1,
            expectedText: '*',
          );
          _expectParseError(
            'a++',
            unicode: u,
            expectedStart: 2,
            expectedEnd: 3,
            expectedText: '+',
          );
          _expectParseError(
            'a*?+',
            unicode: u,
            expectedStart: 3,
            expectedEnd: 4,
            expectedText: '+',
          );
          _expectParseError(
            '^*',
            unicode: u,
            expectedStart: 1,
            expectedEnd: 2,
            expectedText: '*',
          );
          _expectParseError(
            r'\b+',
            unicode: u,
            expectedStart: 2,
            expectedEnd: 3,
            expectedText: '+',
          );
          _expectParseError(
            '{1}',
            unicode: u,
            expectedStart: 0,
            expectedEnd: 3,
            expectedText: '{1}',
          );
        }
      },
    );

    test('#18 quantified positive lookahead (both modes)', () {
      for (final u in const <bool>[true, false]) {
        _expectParseError(
          '(?=a)*',
          unicode: u,
          expectedStart: 5,
          expectedEnd: 6,
          expectedText: '*',
        );
        _expectParseError(
          '(?=a){1}',
          unicode: u,
          expectedStart: 5,
          expectedEnd: 8,
          expectedText: '{1}',
        );
      }
    });

    test('#19 quantifier min > max (both modes)', () {
      for (final u in const <bool>[true, false]) {
        _expectParseError(
          'a{2,1}',
          unicode: u,
          expectedStart: 1,
          expectedEnd: 6,
          expectedText: '{2,1}',
        );
      }
    });

    test('#20 quantifier exceeds maxRepeat (both modes)', () {
      for (final u in const <bool>[true, false]) {
        _expectParseError(
          'a{1001}',
          unicode: u,
          expectedStart: 1,
          expectedEnd: 7,
          expectedText: '{1001}',
        );
        _expectParseError(
          'a{0,1001}',
          unicode: u,
          expectedStart: 1,
          expectedEnd: 9,
          expectedText: '{0,1001}',
        );
        _expectParseError(
          'a{99999999999999999999999}',
          unicode: u,
          expectedStart: 1,
          expectedEnd: 26,
          expectedText: '{99999999999999999999999}',
        );
      }
    });

    test('#21 unmatched ) (both modes)', () {
      for (final u in const <bool>[true, false]) {
        _expectParseError(
          'ab)',
          unicode: u,
          expectedStart: 2,
          expectedEnd: 3,
          expectedText: ')',
        );
      }
    });

    test('#22 unterminated group (both modes)', () {
      for (final u in const <bool>[true, false]) {
        _expectParseError(
          'a(bc',
          unicode: u,
          expectedStart: 1,
          expectedEnd: 4,
          expectedText: '(bc',
        );
        _expectParseError(
          '(?:abc',
          unicode: u,
          expectedStart: 0,
          expectedEnd: 6,
          expectedText: '(?:abc',
        );
        _expectParseError(
          '(?=abc',
          unicode: u,
          expectedStart: 0,
          expectedEnd: 6,
          expectedText: '(?=abc',
        );
        _expectParseError(
          '(?<a>abc',
          unicode: u,
          expectedStart: 0,
          expectedEnd: 8,
          expectedText: '(?<a>abc',
        );
      }
    });

    test(
      '#23 invalid / empty / unterminated capture group name (both modes)',
      () {
        for (final u in const <bool>[true, false]) {
          _expectParseError(
            '(?<>a)',
            unicode: u,
            expectedStart: 0,
            expectedEnd: 4,
            expectedText: '(?<>',
          );
          _expectParseError(
            '(?<1a>a)',
            unicode: u,
            expectedStart: 3,
            expectedEnd: 4,
            expectedText: '1',
          );
          _expectParseError(
            '(?<ab',
            unicode: u,
            expectedStart: 0,
            expectedEnd: 5,
            expectedText: '(?<ab',
          );
          _expectParseError(
            r'(?<a\$>x)',
            unicode: u,
            expectedStart: 4,
            expectedEnd: 6,
            expectedText: r'\$',
          );
        }
      },
    );

    test('#24 duplicate capture group name (both modes)', () {
      for (final u in const <bool>[true, false]) {
        _expectParseError(
          '(?<a>x)(?<a>y)',
          unicode: u,
          expectedStart: 10,
          expectedEnd: 11,
          expectedText: 'a',
        );
        _expectParseError(
          r'(?<a>x)|(?<\u0061>y)',
          unicode: u,
          expectedStart: 11,
          expectedEnd: 17,
          expectedText: r'\u0061',
        );
      }
    });

    test('#25 ES2025 inline modifier group (both modes)', () {
      for (final u in const <bool>[true, false]) {
        _expectParseError(
          '(?i:a)',
          unicode: u,
          expectedStart: 0,
          expectedEnd: 4,
          expectedText: '(?i:',
        );
        _expectParseError(
          '(?im-s:a)',
          unicode: u,
          expectedStart: 0,
          expectedEnd: 7,
          expectedText: '(?im-s:',
        );
        _expectParseError(
          '(?-i:a)',
          unicode: u,
          expectedStart: 0,
          expectedEnd: 5,
          expectedText: '(?-i:',
        );
        _expectParseError(
          '(?i-:a)',
          unicode: u,
          expectedStart: 0,
          expectedEnd: 5,
          expectedText: '(?i-:',
          messageContains: 'Inline flag modifiers',
        );
        _expectParseError(
          '(?-:a)',
          unicode: u,
          expectedStart: 0,
          expectedEnd: 4,
          expectedText: '(?-:',
          messageContains: 'Inline flag modifiers',
        );
      }
    });

    test('#26 lookbehind and negative lookahead (both modes)', () {
      for (final u in const <bool>[true, false]) {
        _expectParseError(
          '(?<=a)b',
          unicode: u,
          expectedStart: 0,
          expectedEnd: 4,
          expectedText: '(?<=',
        );
        _expectParseError(
          '(?<!a)b',
          unicode: u,
          expectedStart: 0,
          expectedEnd: 4,
          expectedText: '(?<!',
        );
        _expectParseError(
          'a(?!b)',
          unicode: u,
          expectedStart: 1,
          expectedEnd: 4,
          expectedText: '(?!',
        );
      }
    });

    test(
      '#27 non-trailing/nested lookahead, invalid group prefix, max depth',
      () {
        _expectParseError(
          'a(?=b)c',
          expectedStart: 1,
          expectedEnd: 6,
          expectedText: '(?=b)',
        );
        _expectParseError(
          'a(?=b(?=c))',
          expectedStart: 5,
          expectedEnd: 10,
          expectedText: '(?=c)',
        );
        _expectParseError(
          '(a(?=b))',
          expectedStart: 2,
          expectedEnd: 7,
          expectedText: '(?=b)',
        );
        _expectParseError(
          '(?x:a)',
          expectedStart: 0,
          expectedEnd: 3,
          expectedText: '(?x',
        );
        _expectParseError(
          '(?',
          expectedStart: 0,
          expectedEnd: 2,
          expectedText: '(?',
        );
        _expectParseError(
          '(?\uD83D\uDE00)',
          expectedStart: 0,
          expectedEnd: 4,
          expectedText: '(?\uD83D\uDE00',
        );
      },
    );
  });

  group('Live Dart 3.14 RegExp compilation parity smoke check', () {
    test(
      'curated valid regular-subset patterns compile in both parseRegex and RegExp',
      () {
        const unicodePatterns = <String>[
          '',
          '|',
          r'^[a-zA-Z_$][\w$]*$',
          r'[\p{ID_Start}$_][\p{ID_Continue}$\u200C\u200D]*',
          r'\p{Script=Greek}+(?=\P{White_Space})',
          r'[\p{scx=Hiragana}\p{scx=Katakana}]+',
          '[\uD83D\uDE00-\uD83D\uDE4F]+',
          r'[\uD83D\uDE00-\uD83D\uDE4F]+',
          r'(?<ident>[a-z]+)|(?<num>\d+(?:\.\d+)?)(?=\b)',
          r'(?:^)+a{0,5}?b{2,}c{3}',
          r'[---][--][--a][a-b--c][a&&b][[]',
          r'(?<\u{10940}>x)',
        ];
        for (final pat in unicodePatterns) {
          final ast = parseRegex(pat, unicode: true);
          _verifySpanInvariants(ast, pat.length);
          expect(
            () => RegExp(pat, unicode: true),
            returnsNormally,
            reason: pat,
          );
        }

        const legacyPatterns = <String>[
          r'\c+[\c-z][\c0\c9\c_]',
          r'[\d-a-z][a-\d-z]',
          r'a{,2}?^{,2}]+}+{+a}',
          r'\x4G\u{41}\p{L}\k[\k][\B\a]',
          r'(?<\u{1E6C0}>x)',
        ];
        for (final pat in legacyPatterns) {
          final ast = parseRegex(pat, unicode: false);
          _verifySpanInvariants(ast, pat.length);
          expect(
            () => RegExp(pat, unicode: false),
            returnsNormally,
            reason: pat,
          );
        }
      },
    );
  });
}
