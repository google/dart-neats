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

import 'dart:convert';

import 'package:re2dart/src/annotations.dart';
import 'package:re2dart/src/dfa/ir.dart';
import 'package:re2dart/src/syntax/ast.dart';
import 'package:test/test.dart';

/// Canonical 2-rule JSON example from `re2dart_design.md` §5.4:
/// `number = (\d+)`, `ws = [ \t\r\n]+`.
const String _designDocCanonicalJson = '''
{
  "format": "re2dart-ir",
  "version": 1,
  "unicode": true,
  "matchPolicy": "longestMatch",
  "alphabet": {
    "classCount": 4,
    "eofClass": 0,
    "ranges": [
      {"start": 0, "end": 9, "classId": 1},
      {"start": 9, "end": 11, "classId": 2},
      {"start": 11, "end": 13, "classId": 1},
      {"start": 13, "end": 14, "classId": 2},
      {"start": 14, "end": 32, "classId": 1},
      {"start": 32, "end": 33, "classId": 2},
      {"start": 33, "end": 48, "classId": 1},
      {"start": 48, "end": 58, "classId": 3},
      {"start": 58, "end": 65536, "classId": 1}
    ]
  },
  "registerCount": 2,
  "needsMarker": false,
  "rules": [
    {
      "id": 0,
      "name": "number",
      "matchEndReg": null,
      "captures": [{"group": 1, "name": null, "startReg": 0, "endReg": 1}]
    },
    {
      "id": 1,
      "name": "ws",
      "matchEndReg": null,
      "captures": []
    }
  ],
  "startStates": {
    "startOfInput": 0,
    "afterLineTerminator": 0,
    "afterWord": 0,
    "afterLeadSurrogate": 0,
    "afterNonWord": 0
  },
  "tagCommands": [
    [],
    [{"op": "setPos", "dst": 0}],
    [{"op": "setPos", "dst": 1}]
  ],
  "states": [
    {
      "id": 0,
      "acceptRule": null,
      "finalTagCmd": 0,
      "eofAcceptRule": null,
      "eofTagCmd": 0,
      "saveMarker": false,
      "transitions": [
        {"classId": 2, "to": 2, "tagCmd": 0, "lookaheadAcceptRule": null, "lookaheadTagCmd": 0},
        {"classId": 3, "to": 1, "tagCmd": 1, "lookaheadAcceptRule": null, "lookaheadTagCmd": 0}
      ]
    },
    {
      "id": 1,
      "acceptRule": 0,
      "finalTagCmd": 2,
      "eofAcceptRule": 0,
      "eofTagCmd": 2,
      "saveMarker": false,
      "transitions": [
        {"classId": 3, "to": 1, "tagCmd": 0, "lookaheadAcceptRule": null, "lookaheadTagCmd": 0}
      ]
    },
    {
      "id": 2,
      "acceptRule": 1,
      "finalTagCmd": 0,
      "eofAcceptRule": 1,
      "eofTagCmd": 0,
      "saveMarker": false,
      "transitions": [
        {"classId": 2, "to": 2, "tagCmd": 0, "lookaheadAcceptRule": null, "lookaheadTagCmd": 0}
      ]
    }
  ]
}
''';

IrAlphabet _singleClassAlphabet() => IrAlphabet(
  classCount: 2,
  ranges: const [IrAlphabetRange(start: 0, end: 65536, classId: 1)],
);

/// Builds an alphabet mapping specific code unit intervals to class IDs `2..`,
/// filling all remaining units in `[0, 65536)` with class `1`.
IrAlphabet _buildAlphabet(List<(int start, int end, int classId)> overrides) {
  final table = List<int>.filled(65536, 1);
  var maxClass = 1;
  for (final (start, end, classId) in overrides) {
    if (classId > maxClass) {
      maxClass = classId;
    }
    for (var cp = start; cp < end; cp++) {
      table[cp] = classId;
    }
  }
  final ranges = <IrAlphabetRange>[];
  var runStart = 0;
  var runClass = table[0];
  for (var i = 1; i < 65536; i++) {
    if (table[i] != runClass) {
      ranges.add(IrAlphabetRange(start: runStart, end: i, classId: runClass));
      runStart = i;
      runClass = table[i];
    }
  }
  ranges.add(IrAlphabetRange(start: runStart, end: 65536, classId: runClass));
  return IrAlphabet(classCount: maxClass + 1, ranges: ranges);
}

void main() {
  group('CodePointRange and set algebra (ast.dart)', () {
    test('CodePointRange construction, bounds, compareTo, and JSON', () {
      const r = CodePointRange(0x41, 0x5B);
      expect(r.start, equals(0x41));
      expect(r.end, equals(0x5B));
      expect(r.length, equals(26));
      expect(r.contains(0x40), isFalse);
      expect(r.contains(0x41), isTrue);
      expect(r.contains(0x5A), isTrue);
      expect(r.contains(0x5B), isFalse);

      const single = CodePointRange.single(0x1F600);
      expect(single.start, equals(0x1F600));
      expect(single.end, equals(0x1F601));
      expect(single.length, equals(1));
      expect(single.contains(0x1F600), isTrue);

      expect(r.compareTo(const CodePointRange(0x41, 0x5C)), isNegative);
      expect(r.compareTo(const CodePointRange(0x42, 0x5B)), isNegative);
      expect(r.compareTo(const CodePointRange(0x41, 0x5B)), equals(0));
      expect(r.toString(), contains('0x41'));

      final roundTripped = CodePointRange.fromJson(
        jsonDecode(jsonEncode(r.toJson())) as Map<String, Object?>,
      );
      expect(roundTripped, equals(r));
      expect(roundTripped.hashCode, equals(r.hashCode));

      expect(
        () => CodePointRange.fromJson({'start': -1, 'end': 5}),
        throwsFormatException,
      );
      expect(
        () => CodePointRange.fromJson({'start': 5, 'end': 5}),
        throwsFormatException,
      );
      expect(
        () => CodePointRange.fromJson({'start': 0, 'end': 0x110001}),
        throwsFormatException,
      );
      expect(
        () => CodePointRange.fromJson({'start': '0', 'end': 1}),
        throwsFormatException,
      );

      // Upper Unicode scalar boundary (0x10FFFF) and full universe [0, 0x110000).
      const upper = CodePointRange.single(0x10FFFF);
      expect(upper.start, equals(0x10FFFF));
      expect(upper.end, equals(0x110000));
      expect(upper.length, equals(1));
      expect(upper.contains(0x10FFFF), isTrue);
      expect(upper.contains(0x10FFFE), isFalse);
      expect(
        const CharClassRange(0x10FFFF, 0x10FFFF).toCodePointRange(),
        equals(upper),
      );
      expect(
        normalizeRanges(const [
          CodePointRange(0, 0x10FFFF),
          CodePointRange.single(0x10FFFF),
        ]),
        equals(const [CodePointRange(0, maxUnicodeCodePoint)]),
      );
      expect(
        complementRanges(const [CodePointRange(0, maxUnicodeCodePoint)]),
        isEmpty,
      );
    });

    test(
      'normalizeRanges sorts, deduplicates, and coalesces touching ranges',
      () {
        expect(normalizeRanges(const <CodePointRange>[]), isEmpty);
        expect(
          normalizeRanges(const [
            CodePointRange(10, 20),
            CodePointRange(0, 5),
            CodePointRange(5, 10),
            CodePointRange(2, 7),
            CodePointRange(10, 20),
            CodePointRange(25, 30),
          ]),
          equals(const [
            CodePointRange(0, 20),
            CodePointRange(25, 30),
          ]),
        );

        // Non-List Iterable input.
        final fromSet = normalizeRanges(<CodePointRange>{
          const CodePointRange(5, 10),
          const CodePointRange(0, 5),
        });
        expect(fromSet, equals(const [CodePointRange(0, 10)]));

        // Already-normalized list returns fresh equal copy.
        final orig = <CodePointRange>[
          const CodePointRange(1, 3),
          const CodePointRange(5, 8),
        ];
        final copy = normalizeRanges(orig);
        expect(copy, equals(orig));
        expect(identical(copy, orig), isFalse);
      },
    );

    test('unionRanges, intersectRanges, complementRanges, subtractRanges', () {
      // Union: bridging, empty, touching, unnormalized.
      expect(
        unionRanges(
          const [CodePointRange(0, 5), CodePointRange(10, 15)],
          const [CodePointRange(5, 10)],
        ),
        equals(const [CodePointRange(0, 15)]),
      );
      expect(
        unionRanges(const [], const [CodePointRange(2, 4)]),
        equals(const [CodePointRange(2, 4)]),
      );
      expect(
        unionRanges(const [CodePointRange(2, 4)], const []),
        equals(const [CodePointRange(2, 4)]),
      );

      // Intersection: touching yields empty, partial overlaps.
      expect(
        intersectRanges(
          const [CodePointRange(0, 5)],
          const [CodePointRange(5, 10)],
        ),
        isEmpty,
      );
      expect(
        intersectRanges(
          const [CodePointRange(0, 10), CodePointRange(20, 30)],
          const [CodePointRange(5, 25)],
        ),
        equals(const [CodePointRange(5, 10), CodePointRange(20, 25)]),
      );

      // Complement: full Unicode, BMP, clipping past maxCodePoint, involution.
      expect(
        complementRanges(const []),
        equals(const [CodePointRange(0, maxUnicodeCodePoint)]),
      );
      expect(
        complementRanges(const [], maxCodePoint: maxBmpCodeUnit),
        equals(const [CodePointRange(0, maxBmpCodeUnit)]),
      );
      expect(
        complementRanges(
          const [CodePointRange(0, maxUnicodeCodePoint)],
          maxCodePoint: maxBmpCodeUnit,
        ),
        isEmpty,
      );
      expect(
        complementRanges(
          const [CodePointRange(0x5000, 0x20000)],
          maxCodePoint: maxBmpCodeUnit,
        ),
        equals(const [CodePointRange(0, 0x5000)]),
      );
      final sample = const [
        CodePointRange(0, 10),
        CodePointRange(20, 50),
        CodePointRange(100, 101),
      ];
      expect(complementRanges(complementRanges(sample)), equals(sample));
      expect(
        () => complementRanges(const [], maxCodePoint: 0),
        throwsRangeError,
      );
      expect(
        () => complementRanges(const [], maxCodePoint: maxUnicodeCodePoint + 1),
        throwsRangeError,
      );

      // Subtract: crucial multi-range span edge case where single B spans A[0] & A[1].
      expect(
        subtractRanges(
          const [CodePointRange(0, 5), CodePointRange(10, 15)],
          const [CodePointRange(3, 12)],
        ),
        equals(const [CodePointRange(0, 3), CodePointRange(12, 15)]),
      );
      expect(
        subtractRanges(
          const [CodePointRange(0, 10)],
          const [CodePointRange(0, 10)],
        ),
        isEmpty,
      );

      // De Morgan's laws: ~(A ∪ B) == ~A ∩ ~B and ~(A ∩ B) == ~A ∪ ~B.
      final a = const [CodePointRange(10, 30), CodePointRange(50, 80)];
      final b = const [CodePointRange(20, 60), CodePointRange(90, 100)];
      expect(
        complementRanges(unionRanges(a, b)),
        equals(intersectRanges(complementRanges(a), complementRanges(b))),
      );
      expect(
        complementRanges(intersectRanges(a, b)),
        equals(unionRanges(complementRanges(a), complementRanges(b))),
      );
      expect(
        subtractRanges(a, b),
        equals(intersectRanges(a, complementRanges(b))),
      );

      // Binary-search membership check.
      expect(rangesContain(const [], 0), isFalse);
      expect(rangesContain(a, 9), isFalse);
      expect(rangesContain(a, 10), isTrue);
      expect(rangesContain(a, 29), isTrue);
      expect(rangesContain(a, 30), isFalse);
      expect(rangesContain(a, 79), isTrue);
      expect(rangesContain(a, 80), isFalse);
    });
  });

  group('RegexNode and CharClassItem AST (ast.dart)', () {
    test('all 10 RegexNode + 4 CharClassItem subtypes round-trip JSON', () {
      const rangeItem = CharClassRange(0x61, 0x7A, spanStart: 1, spanEnd: 4);
      expect(
        rangeItem.toCodePointRange(),
        equals(const CodePointRange(0x61, 0x7B)),
      );

      final ast = SequenceNode(
        [
          const EmptyNode(spanStart: 0, spanEnd: 0),
          const LiteralNode(0x1F600, spanStart: 0, spanEnd: 2),
          CharClassNode(
            [
              const CharClassLiteral(0x5F, spanStart: 3, spanEnd: 4),
              rangeItem,
              const CharClassShorthand(
                ShorthandClass.digit,
                spanStart: 4,
                spanEnd: 6,
              ),
              const CharClassUnicodeProperty(
                'Script',
                'Latin',
                negated: false,
                spanStart: 6,
                spanEnd: 22,
              ),
              const CharClassUnicodeProperty(
                'ASCII',
                null,
                negated: true,
                spanStart: 22,
                spanEnd: 31,
              ),
            ],
            negated: true,
            spanStart: 2,
            spanEnd: 32,
          ),
          const DotNode(spanStart: 32, spanEnd: 33),
          AlternationNode(
            [
              const QuantifierNode(
                LiteralNode(0x61, spanStart: 34, spanEnd: 35),
                min: 1,
                max: null,
                greedy: false,
                spanStart: 34,
                spanEnd: 37,
              ),
              const CaptureNode(
                index: 1,
                name: 'num',
                body: QuantifierNode(
                  LiteralNode(0x30, spanStart: 45, spanEnd: 46),
                  min: 1,
                  max: 4,
                  greedy: true,
                  spanStart: 45,
                  spanEnd: 52,
                ),
                spanStart: 38,
                spanEnd: 53,
              ),
            ],
            spanStart: 34,
            spanEnd: 53,
          ),
          const AssertionNode(
            AssertionKind.wordBoundary,
            spanStart: 53,
            spanEnd: 55,
          ),
          const LookaheadNode(
            LiteralNode(0x21, spanStart: 58, spanEnd: 59),
            spanStart: 55,
            spanEnd: 60,
          ),
        ],
        spanStart: 0,
        spanEnd: 60,
      );

      // Verify exhaustive sealed switch compiles and visits every subtype.
      String describe(RegexNode node) => switch (node) {
        EmptyNode() => 'empty',
        LiteralNode(:final codePoint) => 'lit:$codePoint',
        CharClassNode(:final items) =>
          'cc:${items.map((item) => switch (item) {
            CharClassLiteral() => 'l',
            CharClassRange() => 'r',
            CharClassShorthand() => 's',
            CharClassUnicodeProperty() => 'u',
          }).join()}',
        DotNode() => 'dot',
        SequenceNode(:final children) =>
          'seq(${children.map(describe).join(',')})',
        AlternationNode(:final alternatives) =>
          'alt(${alternatives.map(describe).join('|')})',
        QuantifierNode(:final body) => 'q(${describe(body)})',
        CaptureNode(:final body) => 'cap(${describe(body)})',
        AssertionNode(:final kind) => 'assert:${kind.name}',
        LookaheadNode(:final body) => 'la(${describe(body)})',
      };
      expect(describe(ast), contains('cc:lrsuu'));
      expect(describe(ast), contains('assert:wordBoundary'));
      expect(describe(ast), contains('la(lit:33)'));

      // JSON round-trip preserves exact value equality & hashCode.
      final encoded = jsonEncode(ast.toJson());
      final decoded = RegexNode.fromJson(
        jsonDecode(encoded) as Map<String, Object?>,
      );
      expect(decoded, equals(ast));
      expect(decoded.hashCode, equals(ast.hashCode));
      expect(decoded.structurallyEquals(ast), isTrue);

      // structurallyEquals ignores spanStart/spanEnd, whereas == includes them.
      const litA = LiteralNode(0x61, spanStart: 0, spanEnd: 1);
      const litB = LiteralNode(0x61, spanStart: 10, spanEnd: 11);
      expect(litA == litB, isFalse);
      expect(litA.structurallyEquals(litB), isTrue);
    });

    test(
      'RegexNode.fromJson and CharClassItem.fromJson reject malformed JSON',
      () {
        expect(
          () => RegexNode.fromJson({'type': 'bogus'}),
          throwsFormatException,
        );
        expect(
          () => RegexNode.fromJson({'type': 'literal', 'codePoint': 0x110000}),
          throwsFormatException,
        );
        expect(
          () => RegexNode.fromJson({
            'type': 'quantifier',
            'body': {'type': 'dot'},
            'min': 3,
            'max': 2,
            'greedy': true,
          }),
          throwsFormatException,
        );
        expect(
          () => RegexNode.fromJson({
            'type': 'capture',
            'index': 0,
            'name': null,
            'body': {'type': 'dot'},
          }),
          throwsFormatException,
        );
        expect(
          () => CharClassItem.fromJson({'type': 'unknown'}),
          throwsFormatException,
        );
        expect(
          () => CharClassItem.fromJson({'type': 'range', 'from': 10, 'to': 5}),
          throwsFormatException,
        );
        expect(
          () => CharClassItem.fromJson({'type': 'literal', 'codePoint': -1}),
          throwsFormatException,
        );
        // Negative / inverted source spans in RegexNode.fromJson and CharClassItem.fromJson.
        expect(
          () => RegexNode.fromJson({
            'type': 'dot',
            'spanStart': -1,
            'spanEnd': 1,
          }),
          throwsFormatException,
        );
        expect(
          () => RegexNode.fromJson({
            'type': 'dot',
            'spanStart': 5,
            'spanEnd': 3,
          }),
          throwsFormatException,
        );
        expect(
          () => CharClassItem.fromJson({
            'type': 'literal',
            'codePoint': 0x61,
            'spanStart': -1,
            'spanEnd': 0,
          }),
          throwsFormatException,
        );
        expect(
          () => CharClassItem.fromJson({
            'type': 'range',
            'from': 0x61,
            'to': 0x7A,
            'spanStart': 4,
            'spanEnd': 2,
          }),
          throwsFormatException,
        );
        // Empty CaptureNode name rejected in fromJson and constructor assert.
        expect(
          () => RegexNode.fromJson({
            'type': 'capture',
            'index': 1,
            'name': '',
            'body': {'type': 'dot'},
          }),
          throwsFormatException,
        );
        expect(
          () => CaptureNode(index: 1, name: '', body: const DotNode()),
          throwsA(isA<AssertionError>()),
        );
        expect(
          () => DotNode(spanStart: -1, spanEnd: 0),
          throwsA(isA<AssertionError>()),
        );
        expect(
          () => DotNode(spanStart: 3, spanEnd: 2),
          throwsA(isA<AssertionError>()),
        );
        expect(
          () => CharClassLiteral(0x61, spanStart: -1, spanEnd: 0),
          throwsA(isA<AssertionError>()),
        );
        expect(
          () => CharClassLiteral(0x61, spanStart: 3, spanEnd: 1),
          throwsA(isA<AssertionError>()),
        );
      },
    );
  });

  group('ScannerIr JSON v1 round-trip and 22-invariant validator', () {
    test(
      'parses verbatim re2dart_design.md §5.4 JSON and round-trips identically',
      () {
        final rawMap =
            jsonDecode(_designDocCanonicalJson) as Map<String, Object?>;
        final ir = ScannerIr.fromJson(rawMap);

        expect(ir.format, equals('re2dart-ir'));
        expect(ir.version, equals(1));
        expect(ir.unicode, isTrue);
        expect(ir.unicodeIgnoreCaseWordBoundary, isFalse);
        expect(ir.matchPolicy, equals(MatchPolicy.longestMatch));
        expect(ir.alphabet.classCount, equals(4));
        expect(ir.alphabet.eofClass, equals(0));
        expect(ir.registerCount, equals(2));
        expect(ir.needsMarker, isFalse);
        expect(ir.rules.length, equals(2));
        expect(ir.rules[0].name, equals('number'));
        expect(ir.rules[0].captures.single.group, equals(1));
        expect(ir.tagCommands.length, equals(3));
        expect(ir.states.length, equals(3));

        // unicodeIgnoreCaseWordBoundary MUST be omitted when false.
        final outJson = ir.toJson();
        expect(outJson.containsKey('unicodeIgnoreCaseWordBoundary'), isFalse);
        expect(outJson, equals(rawMap));

        final roundTripped = ScannerIr.fromJson(
          jsonDecode(jsonEncode(outJson)) as Map<String, Object?>,
        );
        expect(roundTripped, equals(ir));
        expect(roundTripped.hashCode, equals(ir.hashCode));
      },
    );

    test(
      'unicodeIgnoreCaseWordBoundary emits true when enabled and round-trips',
      () {
        final ir = ScannerIr(
          unicode: true,
          unicodeIgnoreCaseWordBoundary: true,
          matchPolicy: MatchPolicy.leftmostFirst,
          alphabet: _singleClassAlphabet(),
          registerCount: 3,
          needsMarker: true,
          rules: [
            IrRule(
              id: 0,
              name: 'r0',
              matchEndReg: 2,
              captures: const [
                IrCapture(group: 1, name: 'x', startReg: 0, endReg: 1),
              ],
            ),
          ],
          startStates: const IrStartStates(
            startOfInput: 0,
            afterLineTerminator: 0,
            afterWord: 1,
            afterLeadSurrogate: 0,
            afterNonWord: 1,
          ),
          tagCommands: const [
            [],
            [
              IrTagOp.setPos(0),
              IrTagOp.setNeg(1),
              IrTagOp.copy(dst: 2, src: 0),
            ],
          ],
          states: [
            IrState(
              id: 0,
              transitions: const [
                IrTransition(
                  classId: 1,
                  to: 1,
                  tagCmd: 1,
                  lookaheadAcceptRule: 0,
                  lookaheadTagCmd: 1,
                ),
              ],
            ),
            IrState(
              id: 1,
              acceptRule: 0,
              finalTagCmd: 1,
              eofAcceptRule: 0,
              eofTagCmd: 1,
              saveMarker: true,
            ),
          ],
        );
        ir.validate();
        final json = ir.toJson();
        expect(json['unicodeIgnoreCaseWordBoundary'], isTrue);
        final decoded = ScannerIr.fromJson(
          jsonDecode(jsonEncode(json)) as Map<String, Object?>,
        );
        expect(decoded, equals(ir));
        expect(decoded.unicodeIgnoreCaseWordBoundary, isTrue);
      },
    );

    test('rejects every single one of the 22 schema invariants', () {
      ScannerIr validBase({
        String format = 're2dart-ir',
        int version = 1,
        bool unicode = true,
        bool unicodeIgnoreCaseWordBoundary = false,
        IrAlphabet? alphabet,
        int registerCount = 2,
        bool needsMarker = false,
        List<IrRule>? rules,
        IrStartStates? startStates,
        List<List<IrTagOp>>? tagCommands,
        List<IrState>? states,
      }) => ScannerIr(
        format: format,
        version: version,
        unicode: unicode,
        unicodeIgnoreCaseWordBoundary: unicodeIgnoreCaseWordBoundary,
        matchPolicy: MatchPolicy.longestMatch,
        alphabet: alphabet ?? _singleClassAlphabet(),
        registerCount: registerCount,
        needsMarker: needsMarker,
        rules: rules ?? [IrRule(id: 0, name: 'r0')],
        startStates: startStates ?? const IrStartStates.uniform(0),
        tagCommands: tagCommands ?? const [[]],
        states: states ?? [IrState(id: 0)],
      );

      // 1. format
      expect(
        () => validBase(format: 'wrong').validate(),
        throwsFormatException,
      );
      // 2. version
      expect(() => validBase(version: 2).validate(), throwsFormatException);
      // 3. !unicode && unicodeIgnoreCaseWordBoundary
      expect(
        () => validBase(
          unicode: false,
          unicodeIgnoreCaseWordBoundary: true,
        ).validate(),
        throwsFormatException,
      );
      // 4. alphabet.eofClass != 0
      expect(
        () => validBase(
          alphabet: IrAlphabet(
            classCount: 2,
            eofClass: 1,
            ranges: const [IrAlphabetRange(start: 0, end: 65536, classId: 1)],
          ),
        ).validate(),
        throwsFormatException,
      );
      // 5. alphabet.classCount < 2
      expect(
        () => validBase(
          alphabet: IrAlphabet(
            classCount: 1,
            ranges: const [IrAlphabetRange(start: 0, end: 65536, classId: 1)],
          ),
        ).validate(),
        throwsFormatException,
      );
      // 6. ranges empty / start != 0 / end != 65536
      expect(
        () => validBase(
          alphabet: IrAlphabet(classCount: 2, ranges: const []),
        ).validate(),
        throwsFormatException,
      );
      expect(
        () => validBase(
          alphabet: IrAlphabet(
            classCount: 2,
            ranges: const [IrAlphabetRange(start: 1, end: 65536, classId: 1)],
          ),
        ).validate(),
        throwsFormatException,
      );
      expect(
        () => validBase(
          alphabet: IrAlphabet(
            classCount: 2,
            ranges: const [IrAlphabetRange(start: 0, end: 65535, classId: 1)],
          ),
        ).validate(),
        throwsFormatException,
      );
      // 7. range invalid bounds / gap / bad classId
      expect(
        () => validBase(
          alphabet: IrAlphabet(
            classCount: 2,
            ranges: const [
              IrAlphabetRange(start: 0, end: 10, classId: 1),
              IrAlphabetRange(start: 11, end: 65536, classId: 1),
            ],
          ),
        ).validate(),
        throwsFormatException,
      );
      expect(
        () => validBase(
          alphabet: IrAlphabet(
            classCount: 2,
            ranges: const [IrAlphabetRange(start: 0, end: 65536, classId: 0)],
          ),
        ).validate(),
        throwsFormatException,
      );
      // 8. surjectivity gap (classCount=3 but only class 1 used)
      expect(
        () => validBase(
          alphabet: IrAlphabet(
            classCount: 3,
            ranges: const [IrAlphabetRange(start: 0, end: 65536, classId: 1)],
          ),
        ).validate(),
        throwsFormatException,
      );
      // 9. negative registerCount
      expect(
        () => validBase(registerCount: -1).validate(),
        throwsFormatException,
      );
      // 10. rule.id != i
      expect(
        () => validBase(rules: [IrRule(id: 1, name: 'bad')]).validate(),
        throwsFormatException,
      );
      // 11. matchEndReg out of bounds
      expect(
        () => validBase(
          registerCount: 1,
          rules: [IrRule(id: 0, name: 'r0', matchEndReg: 1)],
        ).validate(),
        throwsFormatException,
      );
      // 12. capture group < 1, duplicate group, empty/dup name, reg OOB
      expect(
        () => validBase(
          rules: [
            IrRule(
              id: 0,
              name: 'r0',
              captures: const [
                IrCapture(group: 0, name: null, startReg: 0, endReg: 1),
              ],
            ),
          ],
        ).validate(),
        throwsFormatException,
      );
      expect(
        () => validBase(
          rules: [
            IrRule(
              id: 0,
              name: 'r0',
              captures: const [
                IrCapture(group: 1, name: 'a', startReg: 0, endReg: 1),
                IrCapture(group: 1, name: 'b', startReg: 0, endReg: 1),
              ],
            ),
          ],
        ).validate(),
        throwsFormatException,
      );
      expect(
        () => validBase(
          rules: [
            IrRule(
              id: 0,
              name: 'r0',
              captures: const [
                IrCapture(group: 1, name: '', startReg: 0, endReg: 1),
              ],
            ),
          ],
        ).validate(),
        throwsFormatException,
      );
      expect(
        () => validBase(
          rules: [
            IrRule(
              id: 0,
              name: 'r0',
              captures: const [
                IrCapture(group: 1, name: 'x', startReg: 0, endReg: 1),
                IrCapture(group: 2, name: 'x', startReg: 0, endReg: 1),
              ],
            ),
          ],
        ).validate(),
        throwsFormatException,
      );
      expect(
        () => validBase(
          registerCount: 1,
          rules: [
            IrRule(
              id: 0,
              name: 'r0',
              captures: const [
                IrCapture(group: 1, name: 'x', startReg: 0, endReg: 1),
              ],
            ),
          ],
        ).validate(),
        throwsFormatException,
      );
      // 13. tagCommands empty or tagCommands[0] non-empty
      expect(
        () => validBase(tagCommands: const []).validate(),
        throwsFormatException,
      );
      expect(
        () => validBase(
          tagCommands: const [
            [IrTagOp.setPos(0)],
          ],
        ).validate(),
        throwsFormatException,
      );
      // 14. IrTagOp dst/src OOB
      expect(
        () => validBase(
          registerCount: 1,
          tagCommands: const [
            [],
            [IrTagOp.setPos(1)],
          ],
        ).validate(),
        throwsFormatException,
      );
      expect(
        () => validBase(
          registerCount: 1,
          tagCommands: const [
            [],
            [IrTagOp.copy(dst: 0, src: 1)],
          ],
        ).validate(),
        throwsFormatException,
      );
      // 15. states empty
      expect(
        () => validBase(states: const []).validate(),
        throwsFormatException,
      );
      // 16. startStates out of bounds
      expect(
        () => validBase(
          startStates: const IrStartStates(
            startOfInput: 0,
            afterLineTerminator: 0,
            afterWord: 1,
            afterLeadSurrogate: 0,
            afterNonWord: 0,
          ),
        ).validate(),
        throwsFormatException,
      );
      // 17. state.id != i / acceptRule OOB
      expect(
        () => validBase(states: [IrState(id: 5)]).validate(),
        throwsFormatException,
      );
      expect(
        () => validBase(
          states: [IrState(id: 0, acceptRule: 1, eofAcceptRule: 1)],
        ).validate(),
        throwsFormatException,
      );
      // 18. cleanliness: acceptRule == null && finalTagCmd != 0; eofAcceptRule == null && eofTagCmd != 0
      expect(
        () => validBase(
          tagCommands: const [
            [],
            [IrTagOp.setPos(0)],
          ],
          states: [IrState(id: 0, finalTagCmd: 1)],
        ).validate(),
        throwsFormatException,
      );
      expect(
        () => validBase(
          tagCommands: const [
            [],
            [IrTagOp.setPos(0)],
          ],
          states: [IrState(id: 0, eofTagCmd: 1)],
        ).validate(),
        throwsFormatException,
      );
      // 19. saveMarker without acceptRule or without needsMarker
      expect(
        () => validBase(
          needsMarker: true,
          states: [IrState(id: 0, saveMarker: true)],
        ).validate(),
        throwsFormatException,
      );
      expect(
        () => validBase(
          needsMarker: false,
          states: [
            IrState(id: 0, acceptRule: 0, eofAcceptRule: 0, saveMarker: true),
          ],
        ).validate(),
        throwsFormatException,
      );
      // 20. acceptRule != null requires matching eofAcceptRule/eofTagCmd & no lookaheadAcceptRule
      expect(
        () => validBase(
          states: [IrState(id: 0, acceptRule: 0, eofAcceptRule: null)],
        ).validate(),
        throwsFormatException,
      );
      expect(
        () => validBase(
          tagCommands: const [
            [],
            [IrTagOp.setPos(0)],
          ],
          states: [
            IrState(
              id: 0,
              acceptRule: 0,
              finalTagCmd: 1,
              eofAcceptRule: 0,
              eofTagCmd: 0,
            ),
          ],
        ).validate(),
        throwsFormatException,
      );
      expect(
        () => validBase(
          states: [
            IrState(
              id: 0,
              acceptRule: 0,
              eofAcceptRule: 0,
              transitions: const [
                IrTransition(classId: 1, to: null, lookaheadAcceptRule: 0),
              ],
            ),
          ],
        ).validate(),
        throwsFormatException,
      );
      // 21. transition duplicate classId / target OOB / classId OOB
      expect(
        () => validBase(
          states: [
            IrState(
              id: 0,
              transitions: const [
                IrTransition(classId: 1, to: 0),
                IrTransition(classId: 1, to: 0),
              ],
            ),
          ],
        ).validate(),
        throwsFormatException,
      );
      expect(
        () => validBase(
          states: [
            IrState(
              id: 0,
              transitions: const [IrTransition(classId: 1, to: 2)],
            ),
          ],
        ).validate(),
        throwsFormatException,
      );
      // 22. dead transition tagCmd != 0; lookaheadAcceptRule == null && lookaheadTagCmd != 0
      expect(
        () => validBase(
          tagCommands: const [
            [],
            [IrTagOp.setPos(0)],
          ],
          states: [
            IrState(
              id: 0,
              transitions: const [
                IrTransition(classId: 1, to: null, tagCmd: 1),
              ],
            ),
          ],
        ).validate(),
        throwsFormatException,
      );
      expect(
        () => validBase(
          tagCommands: const [
            [],
            [IrTagOp.setPos(0)],
          ],
          states: [
            IrState(
              id: 0,
              transitions: const [
                IrTransition(classId: 1, to: 0, lookaheadTagCmd: 1),
              ],
            ),
          ],
        ).validate(),
        throwsFormatException,
      );

      // IrTagOp.fromJson negative tests.
      expect(
        () => IrTagOp.fromJson({'op': 'setPos', 'dst': 0, 'src': 1}),
        throwsFormatException,
      );
      expect(
        () => IrTagOp.fromJson({'op': 'setNeg', 'dst': 0, 'src': 1}),
        throwsFormatException,
      );
      expect(
        () => IrTagOp.fromJson({'op': 'badOp', 'dst': 0}),
        throwsFormatException,
      );
    });
  });

  group('Reference interpretScannerIr execution semantics', () {
    test('executes design-doc 2-rule IR on numbers, whitespace, and EOF', () {
      final ir = ScannerIr.fromJson(
        jsonDecode(_designDocCanonicalJson) as Map<String, Object?>,
      );

      expect(
        interpretScannerIr(ir, '42', 0),
        equals(IrMatch(ruleId: 0, start: 0, end: 2, captures: const [(0, 2)])),
      );
      expect(
        interpretScannerIr(ir, '42x', 0),
        equals(IrMatch(ruleId: 0, start: 0, end: 2, captures: const [(0, 2)])),
      );
      expect(
        interpretScannerIr(ir, '  \t\n456', 0),
        equals(IrMatch(ruleId: 1, start: 0, end: 4)),
      );
      expect(
        interpretScannerIr(ir, '  \t\n456', 4),
        equals(IrMatch(ruleId: 0, start: 4, end: 7, captures: const [(4, 7)])),
      );
      expect(interpretScannerIr(ir, '', 0), isNull);
      expect(interpretScannerIr(ir, '42', 2), isNull);
      expect(() => interpretScannerIr(ir, '42', -1), throwsRangeError);
      expect(() => interpretScannerIr(ir, '42', 3), throwsRangeError);
    });

    test('OptionallyStepBackToLeadSurrogate sticky vs non-sticky & unicode', () {
      // Alphabet: class 2 = lead surrogate [0xD800..0xDC00), class 3 = trail [0xDC00..0xE000), class 1 = other.
      final alpha = _buildAlphabet([
        (0xD800, 0xDC00, 2),
        (0xDC00, 0xE000, 3),
      ]);
      // Rule 0: matches astral pair (class 2 followed by class 3).
      // State 0 ->(2)-> State 1 ->(3)-> State 2 (accept 0).
      // Also state 3 (afterLeadSurrogate) accepts 0 immediately at pos (models \B inside surrogate pair).
      ScannerIr buildIr({
        required bool unicode,
        required bool acceptAfterLead,
      }) => ScannerIr(
        unicode: unicode,
        matchPolicy: MatchPolicy.leftmostFirst,
        alphabet: alpha,
        registerCount: 0,
        needsMarker: false,
        rules: [IrRule(id: 0, name: 'astral')],
        startStates: IrStartStates(
          startOfInput: 0,
          afterLineTerminator: 0,
          afterWord: 0,
          afterLeadSurrogate: acceptAfterLead ? 3 : 0,
          afterNonWord: 0,
        ),
        tagCommands: const [[]],
        states: [
          IrState(
            id: 0,
            transitions: const [IrTransition(classId: 2, to: 1)],
          ),
          IrState(
            id: 1,
            transitions: const [IrTransition(classId: 3, to: 2)],
          ),
          IrState(id: 2, acceptRule: 0, eofAcceptRule: 0),
          IrState(id: 3, acceptRule: 0, eofAcceptRule: 0),
        ],
      );

      final unicodeIr = buildIr(unicode: true, acceptAfterLead: false);
      // '😀' is [0xD83D, 0xDE00]. At start=1, step-back to 0 matches [0..2]!
      expect(
        interpretScannerIr(unicodeIr, '😀', 1),
        equals(IrMatch(ruleId: 0, start: 0, end: 2)),
      );
      // With stickySurrogateStepBack: false, does NOT step back -> null.
      expect(
        interpretScannerIr(unicodeIr, '😀', 1, stickySurrogateStepBack: false),
        isNull,
      );
      // With unicode: false, does NOT step back -> null.
      final legacyIr = buildIr(unicode: false, acceptAfterLead: false);
      expect(interpretScannerIr(legacyIr, '😀', 1), isNull);

      // Step-back fails at start-1 and falls back cleanly to start (afterLeadSurrogate):
      // Input 'a😀' has 'a' at 0, 0xD83D at 1, 0xDE00 at 2.
      // At start=2, start-1=1 is lead surrogate -> wait: let's build an IR that
      // rejects start-1 (afterWord doesn't match) and accepts at start=2 (afterLeadSurrogate).
      final fallbackIr = ScannerIr(
        unicode: true,
        matchPolicy: MatchPolicy.leftmostFirst,
        alphabet: alpha,
        registerCount: 0,
        needsMarker: false,
        rules: [IrRule(id: 0, name: 'nonWordBoundary')],
        startStates: const IrStartStates(
          startOfInput: 0,
          afterLineTerminator: 0,
          afterWord: 0, // rejects at index 1 ('a' precedes 0xD83D)
          afterLeadSurrogate: 1, // accepts at index 2 (0xD83D precedes 0xDE00)
          afterNonWord: 0,
        ),
        tagCommands: const [[]],
        states: [
          IrState(id: 0),
          IrState(id: 1, acceptRule: 0, eofAcceptRule: 0),
        ],
      );
      expect(
        interpretScannerIr(fallbackIr, 'a😀', 2),
        equals(IrMatch(ruleId: 0, start: 2, end: 2)),
      );

      // Lone lead or lone trail surrogate never steps back.
      expect(interpretScannerIr(unicodeIr, '\uD83D!', 1), isNull);
      expect(interpretScannerIr(unicodeIr, '!\uDE00', 1), isNull);
      expect(interpretScannerIr(unicodeIr, '😀', 2), isNull);
    });

    test('all 5 StartContext dispatches including /iu word boundary and CRLF', () {
      // 5 rules, one accepting immediately in each of the 5 start states.
      ScannerIr buildContextIr({
        required bool unicode,
        required bool unicodeIgnoreCaseWordBoundary,
      }) => ScannerIr(
        unicode: unicode,
        unicodeIgnoreCaseWordBoundary: unicodeIgnoreCaseWordBoundary,
        matchPolicy: MatchPolicy.longestMatch,
        alphabet: _singleClassAlphabet(),
        registerCount: 0,
        needsMarker: false,
        rules: [
          IrRule(id: 0, name: 'startOfInput'),
          IrRule(id: 1, name: 'afterLineTerminator'),
          IrRule(id: 2, name: 'afterWord'),
          IrRule(id: 3, name: 'afterLeadSurrogate'),
          IrRule(id: 4, name: 'afterNonWord'),
        ],
        startStates: const IrStartStates(
          startOfInput: 0,
          afterLineTerminator: 1,
          afterWord: 2,
          afterLeadSurrogate: 3,
          afterNonWord: 4,
        ),
        tagCommands: const [[]],
        states: [
          for (var i = 0; i < 5; i++)
            IrState(id: i, acceptRule: i, eofAcceptRule: i),
        ],
      );

      final irIu = buildContextIr(
        unicode: true,
        unicodeIgnoreCaseWordBoundary: true,
      );
      expect(interpretScannerIr(irIu, 'x', 0)?.ruleId, equals(0));
      expect(interpretScannerIr(irIu, '\nx', 1)?.ruleId, equals(1));
      expect(interpretScannerIr(irIu, '\rx', 1)?.ruleId, equals(1));
      // Unconditional \r before \n -> afterLineTerminator (no CRLF exception).
      expect(interpretScannerIr(irIu, '\r\n', 1)?.ruleId, equals(1));
      expect(interpretScannerIr(irIu, '\u2028x', 1)?.ruleId, equals(1));
      expect(interpretScannerIr(irIu, '\u2029x', 1)?.ruleId, equals(1));
      expect(interpretScannerIr(irIu, 'ax', 1)?.ruleId, equals(2));
      expect(interpretScannerIr(irIu, '_x', 1)?.ruleId, equals(2));
      expect(interpretScannerIr(irIu, '9x', 1)?.ruleId, equals(2));
      // /iu U+017F (ſ) and U+212A (K) -> afterWord when enabled.
      expect(interpretScannerIr(irIu, '\u017Fx', 1)?.ruleId, equals(2));
      expect(interpretScannerIr(irIu, '\u212Ax', 1)?.ruleId, equals(2));
      // Lead surrogate -> afterLeadSurrogate when unicode: true.
      expect(
        interpretScannerIr(
          irIu,
          '\uD83Dx',
          1,
          stickySurrogateStepBack: false,
        )?.ruleId,
        equals(3),
      );
      expect(interpretScannerIr(irIu, '!x', 1)?.ruleId, equals(4));

      // Without unicodeIgnoreCaseWordBoundary, ſ and K classify as afterNonWord.
      final irU = buildContextIr(
        unicode: true,
        unicodeIgnoreCaseWordBoundary: false,
      );
      expect(interpretScannerIr(irU, '\u017Fx', 1)?.ruleId, equals(4));
      expect(interpretScannerIr(irU, '\u212Ax', 1)?.ruleId, equals(4));

      // With unicode: false, lead surrogate classifies as afterNonWord.
      final irLegacy = buildContextIr(
        unicode: false,
        unicodeIgnoreCaseWordBoundary: false,
      );
      expect(interpretScannerIr(irLegacy, '\uD83Dx', 1)?.ruleId, equals(4));
    });

    test('start-state saveMarker & !saveMarker EOF non-idempotent copy guard', () {
      // Non-idempotent chained copy: r0 = r1; r1 = r2.
      // Start state 0 has saveMarker: true, acceptRule: 0, finalTagCmd: 1 (sets r0=pos, r1=pos).
      // State 0 --('a', class 2)--> State 1 (saveMarker: true, acceptRule: 0, finalTagCmd: 2).
      // cmd 2: setPos(2), copy(dst: 0, src: 1), copy(dst: 1, src: 2).
      // On "a": entering State 0 runs cmd 1 -> (r0=0, r1=0).
      // On 'a' -> State 1 (pos=1): entering State 1 runs cmd 2 ONCE -> r2=1, r0=0, r1=1 -> capture (0, 1)!
      // If EOF wrongly re-ran eofTagCmd (cmd 2) a second time, r0 would become 1 -> capture (1, 1) (BUG!).
      final alpha = _buildAlphabet([(0x61, 0x62, 2)]);
      final ir = ScannerIr(
        unicode: true,
        matchPolicy: MatchPolicy.longestMatch,
        alphabet: alpha,
        registerCount: 3,
        needsMarker: true,
        rules: [
          IrRule(
            id: 0,
            name: 'optA',
            captures: const [
              IrCapture(group: 1, name: 'g', startReg: 0, endReg: 1),
            ],
          ),
        ],
        startStates: const IrStartStates.uniform(0),
        tagCommands: const [
          [],
          [IrTagOp.setPos(0), IrTagOp.setPos(1)],
          [
            IrTagOp.setPos(2),
            IrTagOp.copy(dst: 0, src: 1),
            IrTagOp.copy(dst: 1, src: 2),
          ],
        ],
        states: [
          IrState(
            id: 0,
            acceptRule: 0,
            finalTagCmd: 1,
            eofAcceptRule: 0,
            eofTagCmd: 1,
            saveMarker: true,
            transitions: const [IrTransition(classId: 2, to: 1)],
          ),
          IrState(
            id: 1,
            acceptRule: 0,
            finalTagCmd: 2,
            eofAcceptRule: 0,
            eofTagCmd: 2,
            saveMarker: true,
          ),
        ],
      );
      ir.validate();

      // Empty input: start state saveMarker runs once -> (0, 0).
      expect(
        interpretScannerIr(ir, '', 0),
        equals(IrMatch(ruleId: 0, start: 0, end: 0, captures: const [(0, 0)])),
      );
      // "a": reaches EOF in saveMarker state 1 -> cmd 2 MUST run once -> (0, 1).
      expect(
        interpretScannerIr(ir, 'a', 0),
        equals(IrMatch(ruleId: 0, start: 0, end: 1, captures: const [(0, 1)])),
      );
      // "x": dead arc from start state -> keeps start-state fallback (0, 0).
      expect(
        interpretScannerIr(ir, 'x', 0),
        equals(IrMatch(ruleId: 0, start: 0, end: 0, captures: const [(0, 0)])),
      );
    });

    test('pre-step lookahead runs BEFORE consuming tagCmd; dead-arc lookahead', () {
      // Alphabet: 'a' -> 2, ' ' -> 3, '!' -> 4, other -> 1.
      // State 0 --('a', tagCmd: setPos(0))--> State 1.
      // State 1 --(' ', lookaheadAcceptRule: 0, lookaheadTagCmd: setPos(1),
      //             to: 2, tagCmd: setNeg(0))--> State 2 (dead on EOF/other).
      // On "a ": at State 1 seeing ' ' (pos=1):
      //   1. lookaheadTagCmd sets r1=1 and accepts rule 0 with (r0=0, r1=1).
      //   2. consuming tagCmd runs setNeg(0) ONLY AFTER lookahead!
      // Wait: since useEffectiveEnd is false, wait — if consuming tagCmd ran setNeg(0)
      // on r0 directly, r0 would be -1! Realistic compiled IR uses a separate working reg
      // (copy(dst: 1, src: 0) in lookaheadTagCmd, then setPos(0) in consuming tagCmd)!
      // Let's model that exact realistic LA-TDFA pattern:
      // r0 = working start, r1 = final start, r2 = final end.
      // State 0 --('a', setPos(0))--> State 1.
      // State 1 --(' ', lookaheadAcceptRule: 0, lookaheadTagCmd: [copy(1,0), setPos(2)],
      //             to: 2, tagCmd: [setPos(0)])--> State 2 (non-accepting).
      // If consuming tagCmd [setPos(0)] wrongly ran BEFORE lookaheadTagCmd [copy(1,0)],
      // r1 would become 1 instead of 0!
      final alpha = _buildAlphabet([
        (0x61, 0x62, 2), // 'a'
        (0x20, 0x21, 3), // ' '
        (0x21, 0x22, 4), // '!'
      ]);
      final ir = ScannerIr(
        unicode: true,
        matchPolicy: MatchPolicy.longestMatch,
        alphabet: alpha,
        registerCount: 3,
        needsMarker: true,
        rules: [
          IrRule(
            id: 0,
            name: 'word',
            captures: const [
              IrCapture(group: 1, name: 'w', startReg: 1, endReg: 2),
            ],
          ),
        ],
        startStates: const IrStartStates.uniform(0),
        tagCommands: const [
          [],
          [IrTagOp.setPos(0)],
          [IrTagOp.copy(dst: 1, src: 0), IrTagOp.setPos(2)],
        ],
        states: [
          IrState(
            id: 0,
            transitions: const [IrTransition(classId: 2, to: 1, tagCmd: 1)],
          ),
          IrState(
            id: 1,
            eofAcceptRule: 0,
            eofTagCmd: 2,
            transitions: const [
              // Consuming + lookahead arc on ' '
              IrTransition(
                classId: 3,
                to: 2,
                tagCmd: 1,
                lookaheadAcceptRule: 0,
                lookaheadTagCmd: 2,
              ),
              // Dead lookahead-only arc on '!'
              IrTransition(
                classId: 4,
                to: null,
                lookaheadAcceptRule: 0,
                lookaheadTagCmd: 2,
              ),
            ],
          ),
          IrState(id: 2),
        ],
      );
      ir.validate();

      // Consuming + pre-step lookahead: r1 must capture 0 (before setPos(0) overwrote r0=1!).
      expect(
        interpretScannerIr(ir, 'a ', 0),
        equals(IrMatch(ruleId: 0, start: 0, end: 1, captures: const [(0, 1)])),
      );
      // Dead lookahead-only arc on '!': accepts at pos=1 with (0, 1).
      expect(
        interpretScannerIr(ir, 'a!', 0),
        equals(IrMatch(ruleId: 0, start: 0, end: 1, captures: const [(0, 1)])),
      );
      // EOF at state 1: accepts via eofAcceptRule at pos=1.
      expect(
        interpretScannerIr(ir, 'a', 0),
        equals(IrMatch(ruleId: 0, start: 0, end: 1, captures: const [(0, 1)])),
      );
      // Dead arc on 'z' (class 1): no acceptRule, no lookahead -> null (EOF must NOT fire!).
      expect(interpretScannerIr(ir, 'az', 0), isNull);
    });

    test('longestMatch + matchEndReg preserves winner captures vs leftmostFirst', () {
      // Models:
      //   Rule 0: (?<x>a)(?=bc)   (matchEndReg: r2, capture x in (r0, r1))
      //   Rule 1: (?<y>ab)        (matchEndReg: null, capture y in (r0, r1))
      // Shared physical capture regs (r0, r1)!
      // Alphabet: 'a'->2, 'b'->3, 'c'->4.
      // State 0 --('a', setPos(0))--> State 1
      // State 1 --('b', setPos(2))--> State 2 (saveMarker: true, acceptRule: 1, finalTagCmd: setPos(1))
      // State 2 --('c')--> State 3 (acceptRule: 0, finalTagCmd: copy(1, 2))
      // On "abc":
      //   - Entering State 2 (pos=2): Rule 1 accepts [0..2] with capture (r0=0, r1=2).
      //   - Stepping 'c' to State 3 (pos=3): Rule 0 executes copy(1, 2) -> r1=1, candEnd=r2=1!
      //   - Under longestMatch: Rule 1 (end=2) > Rule 0 (end=1) -> Rule 1 MUST win with capture (0, 2) intact!
      //   - Under leftmostFirst: Rule 0 overrides Rule 1 -> Rule 0 wins [0..1] with capture (0, 1)!
      final alpha = _buildAlphabet([
        (0x61, 0x62, 2), // 'a'
        (0x62, 0x63, 3), // 'b'
        (0x63, 0x64, 4), // 'c'
      ]);

      ScannerIr buildLookaheadIr(MatchPolicy policy) => ScannerIr(
        unicode: true,
        matchPolicy: policy,
        alphabet: alpha,
        registerCount: 3,
        needsMarker: true,
        rules: [
          IrRule(
            id: 0,
            name: 'aBeforeBc',
            matchEndReg: 2,
            captures: const [
              IrCapture(group: 1, name: 'x', startReg: 0, endReg: 1),
            ],
          ),
          IrRule(
            id: 1,
            name: 'ab',
            captures: const [
              IrCapture(group: 1, name: 'y', startReg: 0, endReg: 1),
            ],
          ),
        ],
        startStates: const IrStartStates.uniform(0),
        tagCommands: const [
          [],
          [IrTagOp.setPos(0)],
          [IrTagOp.setPos(2)],
          [IrTagOp.setPos(1)],
          [IrTagOp.copy(dst: 1, src: 2)],
        ],
        states: [
          IrState(
            id: 0,
            transitions: const [IrTransition(classId: 2, to: 1, tagCmd: 1)],
          ),
          IrState(
            id: 1,
            transitions: const [IrTransition(classId: 3, to: 2, tagCmd: 2)],
          ),
          IrState(
            id: 2,
            acceptRule: 1,
            finalTagCmd: 3,
            eofAcceptRule: 1,
            eofTagCmd: 3,
            saveMarker: true,
            transitions: const [IrTransition(classId: 4, to: 3)],
          ),
          IrState(
            id: 3,
            acceptRule: 0,
            finalTagCmd: 4,
            eofAcceptRule: 0,
            eofTagCmd: 4,
          ),
        ],
      );

      final longestIr = buildLookaheadIr(MatchPolicy.longestMatch);
      longestIr.validate();
      expect(
        interpretScannerIr(longestIr, 'abc', 0),
        equals(IrMatch(ruleId: 1, start: 0, end: 2, captures: const [(0, 2)])),
      );

      final leftmostIr = buildLookaheadIr(MatchPolicy.leftmostFirst);
      leftmostIr.validate();
      expect(
        interpretScannerIr(leftmostIr, 'abc', 0),
        equals(IrMatch(ruleId: 0, start: 0, end: 1, captures: const [(0, 1)])),
      );
    });

    test('partial lookahead (regs[matchEndReg] == -1) & equal-end tie-break', () {
      // Models Rule 0: a(?=b)|cd (matchEndReg = r0; on "cd", r0 stays -1 -> end = 2!)
      // Models Rule 1: c(?=d) (matchEndReg = r0; on "cd", r0 = 1 -> end = 1)
      // Also tests equal-end tie-breaking: Rule 0 ab(?=c) vs Rule 1 ab on "abc" -> Rule 0 wins!
      final alpha = _buildAlphabet([
        (0x61, 0x62, 2), // 'a'
        (0x62, 0x63, 3), // 'b'
        (0x63, 0x64, 4), // 'c'
        (0x64, 0x65, 5), // 'd'
      ]);

      // Partial lookahead rule 0: `a(?=b)|cd` (matchEndReg = 0; optional capture in (1, 2) stays -1 on cd).
      final partialIr = ScannerIr(
        unicode: true,
        matchPolicy: MatchPolicy.longestMatch,
        alphabet: alpha,
        registerCount: 3,
        needsMarker: false,
        rules: [
          IrRule(
            id: 0,
            name: 'partial',
            matchEndReg: 0,
            captures: const [
              IrCapture(group: 1, name: 'opt', startReg: 1, endReg: 2),
            ],
          ),
        ],
        startStates: const IrStartStates.uniform(0),
        tagCommands: const [
          [],
          [IrTagOp.setPos(0)],
          [IrTagOp.setNeg(0)],
        ],
        states: [
          IrState(
            id: 0,
            transitions: const [
              IrTransition(classId: 2, to: 1),
              IrTransition(classId: 4, to: 3),
            ],
          ),
          IrState(
            id: 1,
            transitions: const [IrTransition(classId: 3, to: 2, tagCmd: 1)],
          ),
          IrState(id: 2, acceptRule: 0, eofAcceptRule: 0),
          IrState(
            id: 3,
            transitions: const [IrTransition(classId: 5, to: 4, tagCmd: 2)],
          ),
          IrState(id: 4, acceptRule: 0, eofAcceptRule: 0),
        ],
      );
      partialIr.validate();

      expect(
        interpretScannerIr(partialIr, 'ab', 0),
        equals(IrMatch(ruleId: 0, start: 0, end: 1, captures: const [null])),
      );
      // On "cd", r0 is -1, so effective end falls back cleanly to pos=2!
      expect(
        interpretScannerIr(partialIr, 'cd', 0),
        equals(IrMatch(ruleId: 0, start: 0, end: 2, captures: const [null])),
      );

      // Same partial-lookahead guard under leftmostFirst!
      final partialLeftmost = ScannerIr(
        unicode: true,
        matchPolicy: MatchPolicy.leftmostFirst,
        alphabet: alpha,
        registerCount: 3,
        needsMarker: false,
        rules: partialIr.rules,
        startStates: partialIr.startStates,
        tagCommands: partialIr.tagCommands,
        states: partialIr.states,
      );
      expect(
        interpretScannerIr(partialLeftmost, 'cd', 0),
        equals(IrMatch(ruleId: 0, start: 0, end: 2, captures: const [null])),
      );

      // Equal-end tie-breaking: Rule 0 = ab(?=c) (end 2) vs Rule 1 = ab (end 2) -> Rule 0 wins (0 < 1).
      final tieIr = ScannerIr(
        unicode: true,
        matchPolicy: MatchPolicy.longestMatch,
        alphabet: alpha,
        registerCount: 1,
        needsMarker: true,
        rules: [
          IrRule(id: 0, name: 'abBeforeC', matchEndReg: 0),
          IrRule(id: 1, name: 'ab'),
        ],
        startStates: const IrStartStates.uniform(0),
        tagCommands: const [
          [],
          [IrTagOp.setPos(0)],
        ],
        states: [
          IrState(
            id: 0,
            transitions: const [IrTransition(classId: 2, to: 1)],
          ),
          IrState(
            id: 1,
            transitions: const [IrTransition(classId: 3, to: 2)],
          ),
          IrState(
            id: 2,
            acceptRule: 1,
            eofAcceptRule: 1,
            saveMarker: true,
            transitions: const [IrTransition(classId: 4, to: 3, tagCmd: 1)],
          ),
          IrState(id: 3, acceptRule: 0, eofAcceptRule: 0),
        ],
      );
      tieIr.validate();
      expect(
        interpretScannerIr(tieIr, 'abc', 0),
        equals(IrMatch(ruleId: 0, start: 0, end: 2)),
      );

      // Reversed distinct-rule tie-breaking: Rule 0 = ab (end 2) vs Rule 1 = ab(?=c) (end 2)
      // -> Rule 0 STILL wins (candRule 1 > bestRule 0 MUST lose).
      final tieIrReversed = ScannerIr(
        unicode: true,
        matchPolicy: MatchPolicy.longestMatch,
        alphabet: alpha,
        registerCount: 1,
        needsMarker: true,
        rules: [
          IrRule(id: 0, name: 'ab'),
          IrRule(id: 1, name: 'abBeforeC', matchEndReg: 0),
        ],
        startStates: const IrStartStates.uniform(0),
        tagCommands: const [
          [],
          [IrTagOp.setPos(0)],
        ],
        states: [
          IrState(
            id: 0,
            transitions: const [IrTransition(classId: 2, to: 1)],
          ),
          IrState(
            id: 1,
            transitions: const [IrTransition(classId: 3, to: 2)],
          ),
          IrState(
            id: 2,
            acceptRule: 0,
            eofAcceptRule: 0,
            saveMarker: true,
            transitions: const [IrTransition(classId: 4, to: 3, tagCmd: 1)],
          ),
          IrState(id: 3, acceptRule: 1, eofAcceptRule: 1),
        ],
      );
      tieIrReversed.validate();
      expect(
        interpretScannerIr(tieIrReversed, 'abc', 0),
        equals(IrMatch(ruleId: 0, start: 0, end: 2)),
      );
    });

    test(
      'same-rule greedy lookahead captures a(?=(?<g>b*)) in 1-rule & 2-rule scanners',
      () {
        final alpha = _buildAlphabet([
          (0x61, 0x62, 2), // 'a'
          (0x62, 0x63, 3), // 'b'
          (0x7A, 0x7B, 4), // 'z'
        ]);
        final re = RegExp(r'a(?=(?<g>b*))', unicode: true);

        ScannerIr buildIr({required bool twoRule}) => ScannerIr(
          unicode: true,
          matchPolicy: MatchPolicy.longestMatch,
          alphabet: alpha,
          registerCount: 3,
          needsMarker: true,
          rules: [
            IrRule(
              id: 0,
              name: 'aLookaheadBStar',
              matchEndReg: 0,
              captures: const [
                IrCapture(group: 1, name: 'g', startReg: 1, endReg: 2),
              ],
            ),
            if (twoRule) IrRule(id: 1, name: 'zDummy'),
          ],
          startStates: const IrStartStates.uniform(0),
          tagCommands: const [
            [],
            [IrTagOp.setPos(0), IrTagOp.setPos(1), IrTagOp.setPos(2)],
            [IrTagOp.setPos(2)],
          ],
          states: [
            IrState(
              id: 0,
              transitions: [
                const IrTransition(classId: 2, to: 1),
                if (twoRule) const IrTransition(classId: 4, to: 3),
              ],
            ),
            IrState(
              id: 1,
              acceptRule: 0,
              finalTagCmd: 1,
              eofAcceptRule: 0,
              eofTagCmd: 1,
              saveMarker: true,
              transitions: const [IrTransition(classId: 3, to: 2)],
            ),
            IrState(
              id: 2,
              acceptRule: 0,
              finalTagCmd: 2,
              eofAcceptRule: 0,
              eofTagCmd: 2,
              saveMarker: true,
              transitions: const [IrTransition(classId: 3, to: 2)],
            ),
            if (twoRule) IrState(id: 3, acceptRule: 1, eofAcceptRule: 1),
          ],
        );

        for (final twoRule in const [false, true]) {
          final ir = buildIr(twoRule: twoRule);
          ir.validate();
          for (final input in const ['abbb', 'abbbx', 'a', 'ax']) {
            final expected = re.matchAsPrefix(input)! as RegExpMatch;
            final expectedGroup = expected.namedGroup('g')!;
            final actual = interpretScannerIr(ir, input, 0)!;
            expect(actual.ruleId, equals(0), reason: '$input twoRule=$twoRule');
            expect(actual.start, equals(0), reason: '$input twoRule=$twoRule');
            expect(
              actual.end,
              equals(expected.end),
              reason: '$input twoRule=$twoRule',
            );
            final cap = actual.captures.single!;
            expect(
              input.substring(cap.$1, cap.$2),
              equals(expectedGroup),
              reason: '$input twoRule=$twoRule',
            );
          }
          expect(
            interpretScannerIr(ir, 'abbb', 0),
            equals(
              IrMatch(ruleId: 0, start: 0, end: 1, captures: const [(1, 4)]),
            ),
          );
        }
      },
    );

    test(
      'saveMarker invariance on a(?=(?<tail>b+)) in 1-rule & 2-rule scanners',
      () {
        final alpha = _buildAlphabet([
          (0x61, 0x62, 2), // 'a'
          (0x62, 0x63, 3), // 'b'
          (0x7A, 0x7B, 4), // 'z'
        ]);
        final re = RegExp(r'a(?=(?<tail>b+))', unicode: true);

        ScannerIr buildIr({
          required bool s2SaveMarker,
          required bool twoRule,
        }) => ScannerIr(
          unicode: true,
          matchPolicy: MatchPolicy.longestMatch,
          alphabet: alpha,
          registerCount: 3,
          needsMarker: s2SaveMarker,
          rules: [
            IrRule(
              id: 0,
              name: 'aLookaheadBPlus',
              matchEndReg: 0,
              captures: const [
                IrCapture(group: 1, name: 'tail', startReg: 1, endReg: 2),
              ],
            ),
            if (twoRule) IrRule(id: 1, name: 'zDummy'),
          ],
          startStates: const IrStartStates.uniform(0),
          tagCommands: const [
            [],
            [IrTagOp.setPos(0), IrTagOp.setPos(1)],
            [IrTagOp.setPos(2)],
          ],
          states: [
            IrState(
              id: 0,
              transitions: [
                const IrTransition(classId: 2, to: 1),
                if (twoRule) const IrTransition(classId: 4, to: 3),
              ],
            ),
            IrState(
              id: 1,
              transitions: const [IrTransition(classId: 3, to: 2, tagCmd: 1)],
            ),
            IrState(
              id: 2,
              acceptRule: 0,
              finalTagCmd: 2,
              eofAcceptRule: 0,
              eofTagCmd: 2,
              saveMarker: s2SaveMarker,
              transitions: const [IrTransition(classId: 3, to: 2)],
            ),
            if (twoRule) IrState(id: 3, acceptRule: 1, eofAcceptRule: 1),
          ],
        );

        for (final twoRule in const [false, true]) {
          final irFalse = buildIr(s2SaveMarker: false, twoRule: twoRule)
            ..validate();
          final irTrue = buildIr(s2SaveMarker: true, twoRule: twoRule)
            ..validate();
          for (final input in const ['abbb', 'abbbx', 'a', 'ax']) {
            final expected = re.matchAsPrefix(input) as RegExpMatch?;
            final mFalse = interpretScannerIr(irFalse, input, 0);
            final mTrue = interpretScannerIr(irTrue, input, 0);
            expect(mTrue, equals(mFalse), reason: '$input twoRule=$twoRule');
            if (expected == null) {
              expect(mFalse, isNull);
            } else {
              expect(mFalse!.end, equals(expected.end));
              final cap = mFalse.captures.single!;
              expect(
                input.substring(cap.$1, cap.$2),
                equals(expected.namedGroup('tail')),
              );
            }
          }
          expect(
            interpretScannerIr(irTrue, 'abbb', 0),
            equals(
              IrMatch(ruleId: 0, start: 0, end: 1, captures: const [(1, 4)]),
            ),
          );
        }
      },
    );

    test(
      'same-rule lookahead alternation ((?<x>a)b(?=cde)|(?<y>ab)(?=c)) & single-rule a(?=bcde)|ab(?=c)',
      () {
        final alpha = _buildAlphabet([
          (0x61, 0x62, 2), // 'a'
          (0x62, 0x63, 3), // 'b'
          (0x63, 0x64, 4), // 'c'
          (0x64, 0x65, 5), // 'd'
          (0x65, 0x66, 6), // 'e'
          (0x7A, 0x7B, 7), // 'z'
        ]);

        // 1. (?<x>a)b(?=cde)|(?<y>ab)(?=c) in both 1-rule and 2-rule scanners.
        final reCaptures = RegExp(
          r'(?<x>a)b(?=cde)|(?<y>ab)(?=c)',
          unicode: true,
        );
        ScannerIr buildCapturesIr({required bool twoRule}) => ScannerIr(
          unicode: true,
          matchPolicy: MatchPolicy.longestMatch,
          alphabet: alpha,
          registerCount: 9,
          needsMarker: true,
          rules: [
            IrRule(
              id: 0,
              name: 'altLookahead',
              matchEndReg: 0,
              captures: const [
                IrCapture(group: 1, name: 'x', startReg: 1, endReg: 2),
                IrCapture(group: 2, name: 'y', startReg: 3, endReg: 4),
              ],
            ),
            if (twoRule) IrRule(id: 1, name: 'zDummy'),
          ],
          startStates: const IrStartStates.uniform(0),
          tagCommands: const [
            [],
            [IrTagOp.setPos(5), IrTagOp.setPos(7)], // cmd 1: x/y start
            [IrTagOp.setPos(6)], // cmd 2: x end = 1
            [
              IrTagOp.setPos(0),
              IrTagOp.setPos(8),
            ], // cmd 3: matchEnd = 2, y end = 2
            [
              IrTagOp.setNeg(1),
              IrTagOp.setNeg(2),
              IrTagOp.copy(dst: 3, src: 7),
              IrTagOp.copy(dst: 4, src: 8),
            ], // cmd 4: accept alt2 -> x = null, y = (0, 2)
            [
              IrTagOp.copy(dst: 1, src: 5),
              IrTagOp.copy(dst: 2, src: 6),
              IrTagOp.setNeg(3),
              IrTagOp.setNeg(4),
            ], // cmd 5: accept alt1 -> x = (0, 1), y = null
          ],
          states: [
            IrState(
              id: 0,
              transitions: [
                const IrTransition(classId: 2, to: 1, tagCmd: 1),
                if (twoRule) const IrTransition(classId: 7, to: 6),
              ],
            ),
            IrState(
              id: 1,
              transitions: const [IrTransition(classId: 3, to: 2, tagCmd: 2)],
            ),
            IrState(
              id: 2,
              transitions: const [IrTransition(classId: 4, to: 3, tagCmd: 3)],
            ),
            IrState(
              id: 3,
              acceptRule: 0,
              finalTagCmd: 4,
              eofAcceptRule: 0,
              eofTagCmd: 4,
              saveMarker: true,
              transitions: const [IrTransition(classId: 5, to: 4)],
            ),
            IrState(
              id: 4,
              transitions: const [IrTransition(classId: 6, to: 5)],
            ),
            IrState(
              id: 5,
              acceptRule: 0,
              finalTagCmd: 5,
              eofAcceptRule: 0,
              eofTagCmd: 5,
            ),
            if (twoRule) IrState(id: 6, acceptRule: 1, eofAcceptRule: 1),
          ],
        );

        for (final twoRule in const [false, true]) {
          final ir = buildCapturesIr(twoRule: twoRule)..validate();
          for (final input in const ['abcde', 'abcdx', 'abc', 'ab']) {
            final expected = reCaptures.matchAsPrefix(input) as RegExpMatch?;
            final actual = interpretScannerIr(ir, input, 0);
            if (expected == null) {
              expect(actual, isNull, reason: '$input twoRule=$twoRule');
            } else {
              expect(
                actual!.end,
                equals(expected.end),
                reason: '$input twoRule=$twoRule',
              );
              final xCap = actual.captures[0];
              final yCap = actual.captures[1];
              expect(
                xCap == null ? null : input.substring(xCap.$1, xCap.$2),
                equals(expected.namedGroup('x')),
                reason: 'x on $input twoRule=$twoRule',
              );
              expect(
                yCap == null ? null : input.substring(yCap.$1, yCap.$2),
                equals(expected.namedGroup('y')),
                reason: 'y on $input twoRule=$twoRule',
              );
            }
          }
          expect(
            interpretScannerIr(ir, 'abcde', 0),
            equals(
              IrMatch(
                ruleId: 0,
                start: 0,
                end: 2,
                captures: const [(0, 1), null],
              ),
            ),
          );
          expect(
            interpretScannerIr(ir, 'abcdx', 0),
            equals(
              IrMatch(
                ruleId: 0,
                start: 0,
                end: 2,
                captures: const [null, (0, 2)],
              ),
            ),
          );
        }

        // 2. Single-rule a(?=bcde)|ab(?=c):
        //    - Under leftmostFirst, MUST match RegExp (end == 1 on "abcde",
        //      fallback end == 2 on "abcdx" and "abc").
        //    - Under longestMatch (updated PROJECT.md Decision #5), effective
        //      match end tracking applies even for single-rule scanners, so
        //      "abcde", "abcdx", and "abc" all return end == 2.
        final reSingle = RegExp(r'a(?=bcde)|ab(?=c)', unicode: true);
        ScannerIr buildSingleAltIr(MatchPolicy policy) => ScannerIr(
          unicode: true,
          matchPolicy: policy,
          alphabet: alpha,
          registerCount: 2,
          needsMarker: true,
          rules: [IrRule(id: 0, name: 'singleAlt', matchEndReg: 0)],
          startStates: const IrStartStates.uniform(0),
          tagCommands: const [
            [],
            [IrTagOp.setPos(1)], // r1 = 1
            [IrTagOp.setPos(0)], // r0 = 2
            [IrTagOp.copy(dst: 0, src: 1)], // r0 = 1
          ],
          states: [
            IrState(
              id: 0,
              transitions: const [IrTransition(classId: 2, to: 1)],
            ),
            IrState(
              id: 1,
              transitions: const [IrTransition(classId: 3, to: 2, tagCmd: 1)],
            ),
            IrState(
              id: 2,
              transitions: const [IrTransition(classId: 4, to: 3, tagCmd: 2)],
            ),
            IrState(
              id: 3,
              acceptRule: 0,
              eofAcceptRule: 0,
              saveMarker: true,
              transitions: const [IrTransition(classId: 5, to: 4)],
            ),
            IrState(
              id: 4,
              transitions: const [IrTransition(classId: 6, to: 5)],
            ),
            IrState(
              id: 5,
              acceptRule: 0,
              finalTagCmd: 3,
              eofAcceptRule: 0,
              eofTagCmd: 3,
            ),
          ],
        )..validate();

        final singleAltLeftmostIr = buildSingleAltIr(MatchPolicy.leftmostFirst);
        for (final input in const ['abcde', 'abcdx', 'abc', 'ab']) {
          final expected = reSingle.matchAsPrefix(input);
          final actual = interpretScannerIr(singleAltLeftmostIr, input, 0);
          if (expected == null) {
            expect(actual, isNull, reason: input);
          } else {
            expect(actual!.end, equals(expected.end), reason: input);
          }
        }
        expect(
          interpretScannerIr(singleAltLeftmostIr, 'abcde', 0),
          equals(IrMatch(ruleId: 0, start: 0, end: 1)),
        );
        expect(
          interpretScannerIr(singleAltLeftmostIr, 'abcdx', 0),
          equals(IrMatch(ruleId: 0, start: 0, end: 2)),
        );

        final singleAltLongestIr = buildSingleAltIr(MatchPolicy.longestMatch);
        for (final input in const ['abcde', 'abcdx', 'abc']) {
          expect(
            interpretScannerIr(singleAltLongestIr, input, 0),
            equals(IrMatch(ruleId: 0, start: 0, end: 2)),
            reason: input,
          );
        }
        expect(interpretScannerIr(singleAltLongestIr, 'ab', 0), isNull);
      },
    );
  });

  group('ScannerBindingSpec models', () {
    test(
      'constructs all return kinds and capture types with value equality',
      () {
        final params = <CaptureParamBinding>[
          const CaptureParamBinding(
            paramName: 'span',
            captureGroup: 1,
            dartType: CaptureDartType.fileSpan,
            isNullable: false,
          ),
          const CaptureParamBinding(
            paramName: 'srcSpan',
            captureGroup: 2,
            dartType: CaptureDartType.sourceSpan,
            isNullable: true,
            isNamed: true,
          ),
          const CaptureParamBinding(
            paramName: 'raw',
            captureGroup: 3,
            dartType: CaptureDartType.string,
            isNullable: false,
          ),
          const CaptureParamBinding(
            paramName: 'count',
            captureGroup: 4,
            dartType: CaptureDartType.intType,
            isNullable: false,
            needsOverflowCheck: true,
          ),
          const CaptureParamBinding(
            paramName: 'ratio',
            captureGroup: 5,
            dartType: CaptureDartType.doubleType,
            isNullable: true,
          ),
          const CaptureParamBinding(
            paramName: 'big',
            captureGroup: 6,
            dartType: CaptureDartType.bigIntType,
            isNullable: false,
          ),
        ];

        final spec1 = ScannerBindingSpec(
          className: 'CalcScanner',
          generatedClassName: r'_$CalcScanner',
          tokenType: 'Token',
          isVoidScanner: false,
          rules: [
            RuleActionBinding(
              methodName: 'onNumber',
              returnKind: RuleReturnKind.value,
              params: params,
            ),
            RuleActionBinding(
              methodName: 'onMaybeComment',
              returnKind: RuleReturnKind.nullableValue,
            ),
            RuleActionBinding(
              methodName: 'onWhitespace',
              returnKind: RuleReturnKind.voidSkip,
            ),
          ],
        );
        final spec2 = ScannerBindingSpec(
          className: 'CalcScanner',
          generatedClassName: r'_$CalcScanner',
          tokenType: 'Token',
          isVoidScanner: false,
          rules: [
            RuleActionBinding(
              methodName: 'onNumber',
              returnKind: RuleReturnKind.value,
              params: params,
            ),
            RuleActionBinding(
              methodName: 'onMaybeComment',
              returnKind: RuleReturnKind.nullableValue,
            ),
            RuleActionBinding(
              methodName: 'onWhitespace',
              returnKind: RuleReturnKind.voidSkip,
            ),
          ],
        );

        expect(spec1, equals(spec2));
        expect(spec1.hashCode, equals(spec2.hashCode));
        expect(spec1.constructorName, equals('_'));
        expect(spec1.hasSourceUrlParam, isTrue);
        expect(spec1.toString(), contains('CalcScanner'));
        expect(
          () => spec1.rules.add(
            RuleActionBinding(
              methodName: 'extra',
              returnKind: RuleReturnKind.voidSkip,
            ),
          ),
          throwsUnsupportedError,
        );
      },
    );
  });
}
