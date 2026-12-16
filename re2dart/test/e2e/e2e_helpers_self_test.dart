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
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:source_span/source_span.dart';
import 'package:test/test.dart';

import 'e2e_helpers.dart';

/// Returns a deep-cloned copy of the canonical 2-rule `re2dart-ir` v1 JSON
/// from `re2dart_design.md` (`number = (\d+)`, `ws = [ \t\r\n]+`).
Map<String, Object?> _canonicalTwoRuleIr() {
  const raw = '''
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
  return jsonDecode(raw) as Map<String, Object?>;
}

/// Builds a minimal contiguous alphabet splitting on single ASCII characters
/// (each character in [singleChars] gets class IDs `2, 3, ...`; everything
/// else gets class ID `1`).
Map<String, Object?> _alphabetForChars(List<int> singleChars) {
  final sorted = List<int>.of(singleChars)..sort();
  final classOf = <int, int>{};
  for (var i = 0; i < sorted.length; i++) {
    classOf[sorted[i]] = i + 2;
  }
  final ranges = <Map<String, Object?>>[];
  var cursor = 0;
  for (final cu in sorted) {
    if (cursor < cu) {
      ranges.add(<String, Object?>{'start': cursor, 'end': cu, 'classId': 1});
    }
    ranges.add(<String, Object?>{
      'start': cu,
      'end': cu + 1,
      'classId': classOf[cu]!,
    });
    cursor = cu + 1;
  }
  if (cursor < 65536) {
    ranges.add(<String, Object?>{'start': cursor, 'end': 65536, 'classId': 1});
  }
  return <String, Object?>{
    'classCount': sorted.length + 2,
    'eofClass': 0,
    'ranges': ranges,
  };
}

Map<String, Object?> _allStartStates(int stateId) => <String, Object?>{
  'startOfInput': stateId,
  'afterLineTerminator': stateId,
  'afterWord': stateId,
  'afterLeadSurrogate': stateId,
  'afterNonWord': stateId,
};

Map<String, Object?> _state({
  required int id,
  int? acceptRule,
  int finalTagCmd = 0,
  int? eofAcceptRule,
  int eofTagCmd = 0,
  bool saveMarker = false,
  List<Map<String, Object?>> transitions = const [],
}) => <String, Object?>{
  'id': id,
  'acceptRule': acceptRule,
  'finalTagCmd': finalTagCmd,
  'eofAcceptRule': eofAcceptRule,
  'eofTagCmd': eofTagCmd,
  'saveMarker': saveMarker,
  'transitions': transitions,
};

Map<String, Object?> _trans({
  required int classId,
  int? to,
  int tagCmd = 0,
  int? lookaheadAcceptRule,
  int lookaheadTagCmd = 0,
}) => <String, Object?>{
  'classId': classId,
  'to': to,
  'tagCmd': tagCmd,
  'lookaheadAcceptRule': lookaheadAcceptRule,
  'lookaheadTagCmd': lookaheadTagCmd,
};

void main() {
  // -------------------------------------------------------------------------
  // Group 1: E2eIrMatch
  // -------------------------------------------------------------------------
  group('1. E2eIrMatch', () {
    test('value equality and order-independent hashCode', () {
      const a = E2eIrMatch(
        ruleId: 0,
        start: 1,
        end: 5,
        captures: [(1, 3), null, (3, 3)],
        namedCaptures: {'first': (1, 3), 'opt': null, 'empty': (3, 3)},
      );
      const b = E2eIrMatch(
        ruleId: 0,
        start: 1,
        end: 5,
        captures: [(1, 3), null, (3, 3)],
        namedCaptures: {'empty': (3, 3), 'first': (1, 3), 'opt': null},
      );
      expect(a, equals(b));
      expect(a.hashCode, equals(b.hashCode));
    });

    test('distinguishes empty capture (p, p) from unmatched null', () {
      const withEmpty = E2eIrMatch(
        ruleId: 0,
        start: 0,
        end: 2,
        captures: [(2, 2)],
        namedCaptures: {'g': (2, 2)},
      );
      const withNull = E2eIrMatch(
        ruleId: 0,
        start: 0,
        end: 2,
        captures: [null],
        namedCaptures: {'g': null},
      );
      expect(withEmpty, isNot(equals(withNull)));
    });

    test('distinguishes {a: null} from {b: null} in namedCaptures', () {
      const m1 = E2eIrMatch(
        ruleId: 0,
        start: 0,
        end: 1,
        namedCaptures: {'a': null},
      );
      const m2 = E2eIrMatch(
        ruleId: 0,
        start: 0,
        end: 1,
        namedCaptures: {'b': null},
      );
      expect(m1, isNot(equals(m2)));
    });

    test('inequality across ruleId, start, end, captures, namedCaptures', () {
      const base = E2eIrMatch(
        ruleId: 0,
        start: 0,
        end: 3,
        captures: [(0, 2)],
        namedCaptures: {'x': (0, 2)},
      );
      expect(
        base,
        isNot(
          equals(
            const E2eIrMatch(
              ruleId: 1,
              start: 0,
              end: 3,
              captures: [(0, 2)],
              namedCaptures: {'x': (0, 2)},
            ),
          ),
        ),
      );
      expect(
        base,
        isNot(
          equals(
            const E2eIrMatch(
              ruleId: 0,
              start: 1,
              end: 3,
              captures: [(0, 2)],
              namedCaptures: {'x': (0, 2)},
            ),
          ),
        ),
      );
      expect(
        base,
        isNot(
          equals(
            const E2eIrMatch(
              ruleId: 0,
              start: 0,
              end: 4,
              captures: [(0, 2)],
              namedCaptures: {'x': (0, 2)},
            ),
          ),
        ),
      );
      expect(
        base,
        isNot(
          equals(
            const E2eIrMatch(
              ruleId: 0,
              start: 0,
              end: 3,
              captures: [(0, 1)],
              namedCaptures: {'x': (0, 2)},
            ),
          ),
        ),
      );
      expect(
        base,
        isNot(
          equals(
            const E2eIrMatch(
              ruleId: 0,
              start: 0,
              end: 3,
              captures: [(0, 2)],
              namedCaptures: {'x': (0, 1)},
            ),
          ),
        ),
      );
    });

    test('text, captureText, namedCaptureText, and error bounds', () {
      const input = 'hello 42!';
      const m = E2eIrMatch(
        ruleId: 2,
        start: 6,
        end: 8,
        captures: [(6, 8), null, (8, 8)],
        namedCaptures: {'num': (6, 8), 'opt': null, 'emp': (8, 8)},
      );
      expect(m.text(input), equals('42'));
      expect(m.captureText(input, 1), equals('42'));
      expect(m.captureText(input, 2), isNull);
      expect(m.captureText(input, 3), equals(''));
      expect(m.namedCaptureText(input, 'num'), equals('42'));
      expect(m.namedCaptureText(input, 'opt'), isNull);
      expect(m.namedCaptureText(input, 'emp'), equals(''));
      expect(() => m.captureText(input, 0), throwsRangeError);
      expect(() => m.captureText(input, 4), throwsRangeError);
      expect(() => m.namedCaptureText(input, 'missing'), throwsArgumentError);
      expect(
        m.toString(),
        allOf(
          contains('ruleId: 2'),
          contains('start: 6'),
          contains('end: 8'),
          contains('num'),
        ),
      );
    });
  });

  // -------------------------------------------------------------------------
  // Group 2: expectValidScannerIrJson
  // -------------------------------------------------------------------------
  group('2. expectValidScannerIrJson', () {
    test('accepts canonical re2dart_design.md 2-rule IR', () {
      expectValidScannerIrJson(
        jsonEncode(_canonicalTwoRuleIr()),
        expectedRuleCount: 2,
        expectedUnicode: true,
        expectedMatchPolicy: 'longestMatch',
      );
    });

    test(
      'accepts leftmostFirst + unicode:false + saveMarker + matchEndReg + '
      'copy/setNeg + dead lookahead arc + unicodeIgnoreCaseWordBoundary + '
      'DCE-zeroed eofTagCmd',
      () {
        final ir = <String, Object?>{
          'format': 're2dart-ir',
          'version': 1,
          'unicode': false,
          'unicodeIgnoreCaseWordBoundary': true,
          'matchPolicy': 'leftmostFirst',
          'alphabet': _alphabetForChars([0x61]), // 'a' -> class 2
          'registerCount': 3,
          'needsMarker': true,
          'rules': [
            {
              'id': 0,
              'name': 'r0',
              'matchEndReg': 2,
              'captures': [
                {'group': 1, 'name': 'g1', 'startReg': 0, 'endReg': 1},
              ],
            },
          ],
          'startStates': _allStartStates(0),
          'tagCommands': [
            <Object?>[],
            [
              {'op': 'setPos', 'dst': 0},
              {'op': 'setNeg', 'dst': 1},
              {'op': 'copy', 'dst': 2, 'src': 0},
            ],
          ],
          'states': [
            _state(
              id: 0,
              acceptRule: null,
              finalTagCmd: 0,
              eofAcceptRule: null,
              eofTagCmd: 0,
              saveMarker: false,
              transitions: [
                _trans(
                  classId: 2,
                  to: 1,
                  tagCmd: 1,
                  lookaheadAcceptRule: 0,
                  lookaheadTagCmd: 1,
                ),
                _trans(
                  classId: 1,
                  to: null,
                  tagCmd: 0,
                  lookaheadAcceptRule: 0,
                  lookaheadTagCmd: 1,
                ),
              ],
            ),
            // Pass 8 DCE-safe: saveMarker=true allows eofTagCmd == 0 even when
            // finalTagCmd == 1, as long as eofAcceptRule == acceptRule.
            _state(
              id: 1,
              acceptRule: 0,
              finalTagCmd: 1,
              eofAcceptRule: 0,
              eofTagCmd: 0,
              saveMarker: true,
            ),
          ],
        };
        expectValidScannerIrJson(
          jsonEncode(ir),
          expectedRuleCount: 1,
          expectedUnicode: false,
          expectedMatchPolicy: 'leftmostFirst',
        );
      },
    );

    test('rejects malformed JSON as TestFailure', () {
      expect(
        () => expectValidScannerIrJson('{not valid json'),
        throwsA(isA<TestFailure>()),
      );
    });

    test('rejects non-object top-level JSON', () {
      expect(
        () => expectValidScannerIrJson('[1, 2, 3]'),
        throwsA(isA<TestFailure>()),
      );
    });

    test('rejects wrong format, version, or matchPolicy', () {
      final badFormat = _canonicalTwoRuleIr()..['format'] = 'other';
      expect(
        () => expectValidScannerIrJson(jsonEncode(badFormat)),
        throwsA(isA<TestFailure>()),
      );

      final badVersion = _canonicalTwoRuleIr()..['version'] = 2;
      expect(
        () => expectValidScannerIrJson(jsonEncode(badVersion)),
        throwsA(isA<TestFailure>()),
      );

      final badPolicy = _canonicalTwoRuleIr()..['matchPolicy'] = 'shortest';
      expect(
        () => expectValidScannerIrJson(jsonEncode(badPolicy)),
        throwsA(isA<TestFailure>()),
      );
    });

    test(
      'rejects expectedRuleCount / expectedUnicode / expectedMatchPolicy mismatch',
      () {
        final validJson = jsonEncode(_canonicalTwoRuleIr());
        expect(
          () => expectValidScannerIrJson(validJson, expectedRuleCount: 9),
          throwsA(isA<TestFailure>()),
        );
        expect(
          () => expectValidScannerIrJson(validJson, expectedUnicode: false),
          throwsA(isA<TestFailure>()),
        );
        expect(
          () => expectValidScannerIrJson(
            validJson,
            expectedMatchPolicy: 'leftmostFirst',
          ),
          throwsA(isA<TestFailure>()),
        );
      },
    );

    test(
      'rejects unknown top-level key and non-bool unicodeIgnoreCaseWordBoundary',
      () {
        final extraKey = _canonicalTwoRuleIr()..['extra'] = 1;
        expect(
          () => expectValidScannerIrJson(jsonEncode(extraKey)),
          throwsA(isA<TestFailure>()),
        );

        final badFlag = _canonicalTwoRuleIr()
          ..['unicodeIgnoreCaseWordBoundary'] = 'yes';
        expect(
          () => expectValidScannerIrJson(jsonEncode(badFlag)),
          throwsA(isA<TestFailure>()),
        );
      },
    );

    test('rejects float version 1.0 and empty states list', () {
      final floatVersionJson = jsonEncode(_canonicalTwoRuleIr()).replaceFirst(
        '"version":1',
        '"version":1.0',
      );
      expect(
        () => expectValidScannerIrJson(floatVersionJson),
        throwsA(isA<TestFailure>()),
      );

      final emptyStates = _canonicalTwoRuleIr()..['states'] = <Object?>[];
      expect(
        () => expectValidScannerIrJson(jsonEncode(emptyStates)),
        throwsA(isA<TestFailure>()),
      );
    });

    test('rejects alphabet eofClass != 0', () {
      final ir = _canonicalTwoRuleIr();
      (ir['alphabet'] as Map<String, Object?>)['eofClass'] = 1;
      expect(
        () => expectValidScannerIrJson(jsonEncode(ir)),
        throwsA(isA<TestFailure>()),
      );
    });

    test('rejects alphabet range not starting at 0 or not ending at 65536', () {
      final irStart = _canonicalTwoRuleIr();
      final ranges1 =
          (irStart['alphabet'] as Map<String, Object?>)['ranges']
              as List<Object?>;
      (ranges1.first as Map<String, Object?>)['start'] = 1;
      expect(
        () => expectValidScannerIrJson(jsonEncode(irStart)),
        throwsA(isA<TestFailure>()),
      );

      final irEnd = _canonicalTwoRuleIr();
      final ranges2 =
          (irEnd['alphabet'] as Map<String, Object?>)['ranges']
              as List<Object?>;
      (ranges2.last as Map<String, Object?>)['end'] = 65535;
      expect(
        () => expectValidScannerIrJson(jsonEncode(irEnd)),
        throwsA(isA<TestFailure>()),
      );
    });

    test('rejects alphabet gap and overlap', () {
      final irGap = _canonicalTwoRuleIr();
      final rangesGap =
          (irGap['alphabet'] as Map<String, Object?>)['ranges']
              as List<Object?>;
      (rangesGap[0] as Map<String, Object?>)['end'] = 8;
      expect(
        () => expectValidScannerIrJson(jsonEncode(irGap)),
        throwsA(isA<TestFailure>()),
      );

      final irOverlap = _canonicalTwoRuleIr();
      final rangesOverlap =
          (irOverlap['alphabet'] as Map<String, Object?>)['ranges']
              as List<Object?>;
      (rangesOverlap[0] as Map<String, Object?>)['end'] = 10;
      expect(
        () => expectValidScannerIrJson(jsonEncode(irOverlap)),
        throwsA(isA<TestFailure>()),
      );
    });

    test('rejects alphabet classId == 0 and non-surjective classCount', () {
      final irZero = _canonicalTwoRuleIr();
      final ranges =
          (irZero['alphabet'] as Map<String, Object?>)['ranges']
              as List<Object?>;
      (ranges[0] as Map<String, Object?>)['classId'] = 0;
      expect(
        () => expectValidScannerIrJson(jsonEncode(irZero)),
        throwsA(isA<TestFailure>()),
      );

      final irUnused = _canonicalTwoRuleIr();
      (irUnused['alphabet'] as Map<String, Object?>)['classCount'] = 5;
      expect(
        () => expectValidScannerIrJson(jsonEncode(irUnused)),
        throwsA(isA<TestFailure>()),
      );
    });

    test('rejects non-empty tagCommands[0]', () {
      final ir = _canonicalTwoRuleIr();
      (ir['tagCommands'] as List<Object?>)[0] = [
        {'op': 'setPos', 'dst': 0},
      ];
      expect(
        () => expectValidScannerIrJson(jsonEncode(ir)),
        throwsA(isA<TestFailure>()),
      );
    });

    test(
      'rejects invalid tag op, OOB dst, copy missing src, setPos with src',
      () {
        final badOp = _canonicalTwoRuleIr();
        (badOp['tagCommands'] as List<Object?>)[1] = [
          {'op': 'bogus', 'dst': 0},
        ];
        expect(
          () => expectValidScannerIrJson(jsonEncode(badOp)),
          throwsA(isA<TestFailure>()),
        );

        final oobDst = _canonicalTwoRuleIr();
        (oobDst['tagCommands'] as List<Object?>)[1] = [
          {'op': 'setPos', 'dst': 2},
        ];
        expect(
          () => expectValidScannerIrJson(jsonEncode(oobDst)),
          throwsA(isA<TestFailure>()),
        );

        final missingSrc = _canonicalTwoRuleIr();
        (missingSrc['tagCommands'] as List<Object?>)[1] = [
          {'op': 'copy', 'dst': 0},
        ];
        expect(
          () => expectValidScannerIrJson(jsonEncode(missingSrc)),
          throwsA(isA<TestFailure>()),
        );

        final extraSrc = _canonicalTwoRuleIr();
        (extraSrc['tagCommands'] as List<Object?>)[1] = [
          {'op': 'setPos', 'dst': 0, 'src': 1},
        ];
        expect(
          () => expectValidScannerIrJson(jsonEncode(extraSrc)),
          throwsA(isA<TestFailure>()),
        );
      },
    );

    test('rejects missing startStates key or OOB start state ID', () {
      final missingKey = _canonicalTwoRuleIr();
      (missingKey['startStates'] as Map<String, Object?>).remove('afterWord');
      expect(
        () => expectValidScannerIrJson(jsonEncode(missingKey)),
        throwsA(isA<TestFailure>()),
      );

      final oobStart = _canonicalTwoRuleIr();
      (oobStart['startStates'] as Map<String, Object?>)['startOfInput'] = 99;
      expect(
        () => expectValidScannerIrJson(jsonEncode(oobStart)),
        throwsA(isA<TestFailure>()),
      );
    });

    test(
      'rejects saveMarker invariants and acceptRule/eofAcceptRule mismatches',
      () {
        final saveWithoutAccept = _canonicalTwoRuleIr()..['needsMarker'] = true;
        ((saveWithoutAccept['states'] as List<Object?>)[0]
                as Map<String, Object?>)['saveMarker'] =
            true;
        expect(
          () => expectValidScannerIrJson(jsonEncode(saveWithoutAccept)),
          throwsA(isA<TestFailure>()),
        );

        final saveWithoutNeedsMarker = _canonicalTwoRuleIr();
        ((saveWithoutNeedsMarker['states'] as List<Object?>)[1]
                as Map<String, Object?>)['saveMarker'] =
            true;
        expect(
          () => expectValidScannerIrJson(jsonEncode(saveWithoutNeedsMarker)),
          throwsA(isA<TestFailure>()),
        );

        final mismatchedEof = _canonicalTwoRuleIr();
        ((mismatchedEof['states'] as List<Object?>)[1]
                as Map<String, Object?>)['eofAcceptRule'] =
            null;
        ((mismatchedEof['states'] as List<Object?>)[1]
                as Map<String, Object?>)['eofTagCmd'] =
            0;
        expect(
          () => expectValidScannerIrJson(jsonEncode(mismatchedEof)),
          throwsA(isA<TestFailure>()),
        );

        final nonZeroFinalOnNull = _canonicalTwoRuleIr();
        ((nonZeroFinalOnNull['states'] as List<Object?>)[0]
                as Map<String, Object?>)['finalTagCmd'] =
            1;
        expect(
          () => expectValidScannerIrJson(jsonEncode(nonZeroFinalOnNull)),
          throwsA(isA<TestFailure>()),
        );
      },
    );

    test(
      'rejects duplicate transition classId, to:null with tagCmd, and acceptRule with lookahead',
      () {
        final dupClass = _canonicalTwoRuleIr();
        final s0Trans =
            ((dupClass['states'] as List<Object?>)[0]
                    as Map<String, Object?>)['transitions']
                as List<Object?>;
        s0Trans.add(_trans(classId: 2, to: 1));
        expect(
          () => expectValidScannerIrJson(jsonEncode(dupClass)),
          throwsA(isA<TestFailure>()),
        );

        final deadWithTag = _canonicalTwoRuleIr();
        final s0Trans2 =
            ((deadWithTag['states'] as List<Object?>)[0]
                    as Map<String, Object?>)['transitions']
                as List<Object?>;
        s0Trans2.add(_trans(classId: 1, to: null, tagCmd: 1));
        expect(
          () => expectValidScannerIrJson(jsonEncode(deadWithTag)),
          throwsA(isA<TestFailure>()),
        );

        final acceptWithLa = _canonicalTwoRuleIr();
        final s1Trans =
            ((acceptWithLa['states'] as List<Object?>)[1]
                    as Map<String, Object?>)['transitions']
                as List<Object?>;
        (s1Trans[0] as Map<String, Object?>)['lookaheadAcceptRule'] = 0;
        expect(
          () => expectValidScannerIrJson(jsonEncode(acceptWithLa)),
          throwsA(isA<TestFailure>()),
        );
      },
    );

    test('rejects OOB matchEndReg and duplicate capture group or name', () {
      final oobMatchEnd = _canonicalTwoRuleIr();
      ((oobMatchEnd['rules'] as List<Object?>)[0]
              as Map<String, Object?>)['matchEndReg'] =
          5;
      expect(
        () => expectValidScannerIrJson(jsonEncode(oobMatchEnd)),
        throwsA(isA<TestFailure>()),
      );

      final dupGroup = _canonicalTwoRuleIr();
      ((dupGroup['rules'] as List<Object?>)[0]
          as Map<String, Object?>)['captures'] = [
        {'group': 1, 'name': 'a', 'startReg': 0, 'endReg': 1},
        {'group': 1, 'name': 'b', 'startReg': 0, 'endReg': 1},
      ];
      expect(
        () => expectValidScannerIrJson(jsonEncode(dupGroup)),
        throwsA(isA<TestFailure>()),
      );

      final dupName = _canonicalTwoRuleIr();
      ((dupName['rules'] as List<Object?>)[0]
          as Map<String, Object?>)['captures'] = [
        {'group': 1, 'name': 'same', 'startReg': 0, 'endReg': 1},
        {'group': 2, 'name': 'same', 'startReg': 0, 'endReg': 1},
      ];
      expect(
        () => expectValidScannerIrJson(jsonEncode(dupName)),
        throwsA(isA<TestFailure>()),
      );
    });

    test(
      'Pass-6 fallthru fixpoint rejects lookahead fallback into fallthru state when needsMarker is false',
      () {
        // Models `a\b(?: b)?`: state 1 has lookaheadAcceptRule=0 on ' ' -> state 2
        // (fallthru, eofAcceptRule=null, only 'b' -> state 3).
        Map<String, Object?> makeLookaheadFallbackIr({
          required bool needsMarker,
        }) => <String, Object?>{
          'format': 're2dart-ir',
          'version': 1,
          'unicode': true,
          'matchPolicy': 'longestMatch',
          'alphabet': _alphabetForChars([
            0x20, // ' ' = 2
            0x61, // 'a' = 3
            0x62, // 'b' = 4
          ]),
          'registerCount': 0,
          'needsMarker': needsMarker,
          'rules': [
            {
              'id': 0,
              'name': 'wordOptB',
              'matchEndReg': null,
              'captures': <Object?>[],
            },
          ],
          'startStates': _allStartStates(0),
          'tagCommands': [<Object?>[]],
          'states': [
            _state(id: 0, transitions: [_trans(classId: 3, to: 1)]), // 'a'
            _state(
              id: 1,
              eofAcceptRule: 0,
              transitions: [
                _trans(classId: 1, to: null, lookaheadAcceptRule: 0),
                _trans(classId: 2, to: 2, lookaheadAcceptRule: 0), // ' '
                _trans(classId: 4, to: null, lookaheadAcceptRule: 0),
              ],
            ),
            _state(id: 2, transitions: [_trans(classId: 4, to: 3)]), // 'b'
            _state(id: 3, acceptRule: 0, eofAcceptRule: 0),
          ],
        };

        expect(
          () => expectValidScannerIrJson(
            jsonEncode(makeLookaheadFallbackIr(needsMarker: false)),
          ),
          throwsA(isA<TestFailure>()),
        );
        final valid = makeLookaheadFallbackIr(needsMarker: true);
        expectValidScannerIrJson(jsonEncode(valid));
        expect(
          interpretJsonIr(valid, 'a x', 0),
          equals(const E2eIrMatch(ruleId: 0, start: 0, end: 1)),
        );
        expect(
          interpretJsonIr(valid, 'a b', 0),
          equals(const E2eIrMatch(ruleId: 0, start: 0, end: 3)),
        );
      },
    );

    test(
      'Pass-6 fallthru fixpoint rejects accepting state entering direct or multi-hop fallthru without saveMarker while allowing conservative saveMarker',
      () {
        // Multi-hop fallthru: state 0 (accepting) --'a'--> state 1 (not directly
        // seeded: eofAcceptRule=0 and transitions for all classes 1..2)
        // --'a'--> state 2 (seeded fallthru: acceptRule=null, eofAcceptRule=null).
        // Fixpoint propagates fallthru[2] -> fallthru[1], requiring state 0 saveMarker.
        Map<String, Object?> makeMultiHopIr({
          required bool saveMarker,
          required bool needsMarker,
        }) => <String, Object?>{
          'format': 're2dart-ir',
          'version': 1,
          'unicode': true,
          'matchPolicy': 'longestMatch',
          'alphabet': _alphabetForChars([0x61]), // other=1, 'a'=2
          'registerCount': 0,
          'needsMarker': needsMarker,
          'rules': [
            {
              'id': 0,
              'name': 'r0',
              'matchEndReg': null,
              'captures': <Object?>[],
            },
          ],
          'startStates': _allStartStates(0),
          'tagCommands': [<Object?>[]],
          'states': [
            _state(
              id: 0,
              acceptRule: 0,
              eofAcceptRule: 0,
              saveMarker: saveMarker,
              transitions: [_trans(classId: 2, to: 1)],
            ),
            _state(
              id: 1,
              eofAcceptRule: 0,
              transitions: [
                _trans(classId: 1, to: 3),
                _trans(classId: 2, to: 2),
              ],
            ),
            _state(id: 2, transitions: [_trans(classId: 2, to: 3)]),
            _state(id: 3, acceptRule: 0, eofAcceptRule: 0),
          ],
        };

        expect(
          () => expectValidScannerIrJson(
            jsonEncode(makeMultiHopIr(saveMarker: false, needsMarker: false)),
          ),
          throwsA(isA<TestFailure>()),
        );
        expect(
          () => expectValidScannerIrJson(
            jsonEncode(makeMultiHopIr(saveMarker: false, needsMarker: true)),
          ),
          throwsA(isA<TestFailure>()),
        );
        expectValidScannerIrJson(
          jsonEncode(makeMultiHopIr(saveMarker: true, needsMarker: true)),
        );

        // Direct fallthru: state 0 (accepting, saveMarker=false) -> state 1 (dead).
        final directFallthru = <String, Object?>{
          'format': 're2dart-ir',
          'version': 1,
          'unicode': true,
          'matchPolicy': 'longestMatch',
          'alphabet': _alphabetForChars([0x61]),
          'registerCount': 0,
          'needsMarker': false,
          'rules': [
            {
              'id': 0,
              'name': 'r0',
              'matchEndReg': null,
              'captures': <Object?>[],
            },
          ],
          'startStates': _allStartStates(0),
          'tagCommands': [<Object?>[]],
          'states': [
            _state(
              id: 0,
              acceptRule: 0,
              eofAcceptRule: 0,
              transitions: [_trans(classId: 2, to: 1)],
            ),
            _state(id: 1),
          ],
        };
        expect(
          () => expectValidScannerIrJson(jsonEncode(directFallthru)),
          throwsA(isA<TestFailure>()),
        );

        // Conservative saveMarker=true on non-fallthru accepting state remains valid.
        final conservative = <String, Object?>{
          'format': 're2dart-ir',
          'version': 1,
          'unicode': true,
          'matchPolicy': 'longestMatch',
          'alphabet': _alphabetForChars([0x61]),
          'registerCount': 0,
          'needsMarker': true,
          'rules': [
            {
              'id': 0,
              'name': 'r0',
              'matchEndReg': null,
              'captures': <Object?>[],
            },
          ],
          'startStates': _allStartStates(0),
          'tagCommands': [<Object?>[]],
          'states': [
            _state(
              id: 0,
              acceptRule: 0,
              eofAcceptRule: 0,
              saveMarker: true,
              transitions: [
                _trans(classId: 1, to: 0),
                _trans(classId: 2, to: 0),
              ],
            ),
          ],
        };
        expectValidScannerIrJson(jsonEncode(conservative));
      },
    );

    test(
      'rejects accepting -> matchEndReg != null direct, self-loop, and start-state fallthrough without saveMarker under multi-rule longestMatch (Probe A)',
      () {
        // Rule 0: `ab` (matchEndReg: null), Rule 1: `a(?=bc)` (matchEndReg: 0).
        // State 0 -a-> State 1 -b(setPos reg0=1)-> State 2 (acc 0) -c-> State 3 (acc 1, sink).
        Map<String, Object?> buildProbeAIr({
          required bool saveMarker,
          required bool needsMarker,
        }) => {
          'format': 're2dart-ir',
          'version': 1,
          'unicode': true,
          'matchPolicy': 'longestMatch',
          'alphabet': _alphabetForChars([0x61, 0x62, 0x63]),
          'registerCount': 1,
          'needsMarker': needsMarker,
          'rules': [
            {
              'id': 0,
              'name': 'ab',
              'matchEndReg': null,
              'captures': <Object?>[],
            },
            {
              'id': 1,
              'name': 'a_la_bc',
              'matchEndReg': 0,
              'captures': <Object?>[],
            },
          ],
          'startStates': _allStartStates(0),
          'tagCommands': [
            <Object?>[],
            [
              {'op': 'setPos', 'dst': 0},
            ],
          ],
          'states': [
            _state(
              id: 0,
              transitions: [
                _trans(classId: 2, to: 1),
              ],
            ),
            _state(
              id: 1,
              transitions: [
                _trans(classId: 3, to: 2, tagCmd: 1),
              ],
            ),
            _state(
              id: 2,
              acceptRule: 0,
              eofAcceptRule: 0,
              saveMarker: saveMarker,
              transitions: [
                _trans(classId: 4, to: 3),
              ],
            ),
            _state(
              id: 3,
              acceptRule: 1,
              eofAcceptRule: 1,
            ),
          ],
        };

        for (final needsMarker in [false, true]) {
          expect(
            () => expectValidScannerIrJson(
              jsonEncode(
                buildProbeAIr(saveMarker: false, needsMarker: needsMarker),
              ),
            ),
            throwsA(
              isA<TestFailure>().having(
                (e) => e.message,
                'message',
                contains('saveMarker'),
              ),
            ),
            reason:
                'Direct accepting -> matchEndReg != null must require '
                'saveMarker: true (needsMarker: $needsMarker)',
          );
        }
        expect(
          () => expectValidScannerIrJson(
            jsonEncode(buildProbeAIr(saveMarker: true, needsMarker: false)),
          ),
          throwsA(
            isA<TestFailure>().having(
              (e) => e.message,
              'message',
              contains('needsMarker'),
            ),
          ),
        );
        final validProbeA = buildProbeAIr(saveMarker: true, needsMarker: true);
        expectValidScannerIrJson(jsonEncode(validProbeA));
        expect(
          interpretJsonIr(validProbeA, 'abc', 0),
          equals(const E2eIrMatch(ruleId: 0, start: 0, end: 2)),
        );

        // Self-loop on a state accepting a `matchEndReg != null` rule.
        Map<String, Object?> buildSelfLoopIr({
          required bool saveMarker,
          required bool needsMarker,
        }) => {
          'format': 're2dart-ir',
          'version': 1,
          'unicode': true,
          'matchPolicy': 'longestMatch',
          'alphabet': _alphabetForChars([0x61]),
          'registerCount': 1,
          'needsMarker': needsMarker,
          'rules': [
            {
              'id': 0,
              'name': 'r0',
              'matchEndReg': null,
              'captures': <Object?>[],
            },
            {'id': 1, 'name': 'r1', 'matchEndReg': 0, 'captures': <Object?>[]},
          ],
          'startStates': _allStartStates(0),
          'tagCommands': [
            <Object?>[],
            [
              {'op': 'setPos', 'dst': 0},
            ],
          ],
          'states': [
            _state(
              id: 0,
              acceptRule: 1,
              eofAcceptRule: 1,
              saveMarker: saveMarker,
              transitions: [
                _trans(classId: 1, to: 0, tagCmd: 1),
                _trans(classId: 2, to: 0, tagCmd: 1),
              ],
            ),
          ],
        };

        expect(
          () => expectValidScannerIrJson(
            jsonEncode(buildSelfLoopIr(saveMarker: false, needsMarker: false)),
          ),
          throwsA(
            isA<TestFailure>().having(
              (e) => e.message,
              'message',
              contains('saveMarker'),
            ),
          ),
        );
        expect(
          () => expectValidScannerIrJson(
            jsonEncode(buildSelfLoopIr(saveMarker: true, needsMarker: false)),
          ),
          throwsA(
            isA<TestFailure>().having(
              (e) => e.message,
              'message',
              contains('needsMarker'),
            ),
          ),
        );
        expectValidScannerIrJson(
          jsonEncode(buildSelfLoopIr(saveMarker: true, needsMarker: true)),
        );

        // Start state accepting a nullable rule transitioning into a
        // `matchEndReg != null` accepting state.
        Map<String, Object?> buildStartStateFallthruIr({
          required bool saveMarker,
          required bool needsMarker,
        }) => {
          'format': 're2dart-ir',
          'version': 1,
          'unicode': true,
          'matchPolicy': 'longestMatch',
          'alphabet': _alphabetForChars([0x61]),
          'registerCount': 1,
          'needsMarker': needsMarker,
          'rules': [
            {
              'id': 0,
              'name': 'empty',
              'matchEndReg': null,
              'captures': <Object?>[],
            },
            {
              'id': 1,
              'name': 'la_a',
              'matchEndReg': 0,
              'captures': <Object?>[],
            },
          ],
          'startStates': _allStartStates(0),
          'tagCommands': [
            <Object?>[],
            [
              {'op': 'setPos', 'dst': 0},
            ],
          ],
          'states': [
            _state(
              id: 0,
              acceptRule: 0,
              eofAcceptRule: 0,
              saveMarker: saveMarker,
              transitions: [
                _trans(classId: 2, to: 1, tagCmd: 1),
              ],
            ),
            _state(
              id: 1,
              acceptRule: 1,
              eofAcceptRule: 1,
            ),
          ],
        };

        expect(
          () => expectValidScannerIrJson(
            jsonEncode(
              buildStartStateFallthruIr(saveMarker: false, needsMarker: false),
            ),
          ),
          throwsA(
            isA<TestFailure>().having(
              (e) => e.message,
              'message',
              contains('saveMarker'),
            ),
          ),
        );
        expect(
          () => expectValidScannerIrJson(
            jsonEncode(
              buildStartStateFallthruIr(saveMarker: true, needsMarker: false),
            ),
          ),
          throwsA(
            isA<TestFailure>().having(
              (e) => e.message,
              'message',
              contains('needsMarker'),
            ),
          ),
        );
        expectValidScannerIrJson(
          jsonEncode(
            buildStartStateFallthruIr(saveMarker: true, needsMarker: true),
          ),
        );
      },
    );

    test(
      'rejects multi-hop accepting -> non-accepting -> matchEndReg != null path without saveMarker under multi-rule longestMatch',
      () {
        Map<String, Object?> buildMultiHopIr({
          required bool saveMarker,
          required bool needsMarker,
        }) => {
          'format': 're2dart-ir',
          'version': 1,
          'unicode': true,
          'matchPolicy': 'longestMatch',
          'alphabet': _alphabetForChars([0x61, 0x62]),
          'registerCount': 1,
          'needsMarker': needsMarker,
          'rules': [
            {
              'id': 0,
              'name': 'r0',
              'matchEndReg': null,
              'captures': <Object?>[],
            },
            {'id': 1, 'name': 'r1', 'matchEndReg': 0, 'captures': <Object?>[]},
          ],
          'startStates': _allStartStates(0),
          'tagCommands': [
            <Object?>[],
            [
              {'op': 'setPos', 'dst': 0},
            ],
          ],
          'states': [
            _state(
              id: 0,
              acceptRule: 0,
              eofAcceptRule: 0,
              saveMarker: saveMarker,
              transitions: [
                _trans(classId: 1, to: 1, tagCmd: 1),
                _trans(classId: 2, to: 3),
                _trans(classId: 3, to: 3),
              ],
            ),
            // Intermediate non-accepting state: total non-EOF transitions and
            // non-null eofAcceptRule (matchEndReg == null), so it is ONLY
            // fallthrough because of its edge to state 2 (matchEndReg != null).
            _state(
              id: 1,
              eofAcceptRule: 0,
              transitions: [
                _trans(classId: 1, to: 3),
                _trans(classId: 2, to: 2),
                _trans(classId: 3, to: 3),
              ],
            ),
            _state(
              id: 2,
              acceptRule: 1,
              eofAcceptRule: 1,
              transitions: [
                _trans(classId: 1, to: 3),
                _trans(classId: 2, to: 3),
                _trans(classId: 3, to: 3),
              ],
            ),
            _state(
              id: 3,
              acceptRule: 0,
              eofAcceptRule: 0,
              transitions: [
                _trans(classId: 1, to: 3),
                _trans(classId: 2, to: 3),
                _trans(classId: 3, to: 3),
              ],
            ),
          ],
        };

        expect(
          () => expectValidScannerIrJson(
            jsonEncode(buildMultiHopIr(saveMarker: false, needsMarker: false)),
          ),
          throwsA(
            isA<TestFailure>().having(
              (e) => e.message,
              'message',
              contains('saveMarker'),
            ),
          ),
        );
        expect(
          () => expectValidScannerIrJson(
            jsonEncode(buildMultiHopIr(saveMarker: true, needsMarker: false)),
          ),
          throwsA(
            isA<TestFailure>().having(
              (e) => e.message,
              'message',
              contains('needsMarker'),
            ),
          ),
        );
        expectValidScannerIrJson(
          jsonEncode(buildMultiHopIr(saveMarker: true, needsMarker: true)),
        );
      },
    );

    test(
      'rejects lookahead fallback -> matchEndReg != null without needsMarker (Probe C) and seeds fallthru from EOF and lookaheadAcceptRule',
      () {
        Map<String, Object?> buildProbeCIr({required bool needsMarker}) => {
          'format': 're2dart-ir',
          'version': 1,
          'unicode': true,
          'matchPolicy': 'longestMatch',
          'alphabet': _alphabetForChars([0x61, 0x62]),
          'registerCount': 1,
          'needsMarker': needsMarker,
          'rules': [
            {
              'id': 0,
              'name': 'r0',
              'matchEndReg': null,
              'captures': <Object?>[],
            },
            {'id': 1, 'name': 'r1', 'matchEndReg': 0, 'captures': <Object?>[]},
          ],
          'startStates': _allStartStates(0),
          'tagCommands': [
            <Object?>[],
            [
              {'op': 'setPos', 'dst': 0},
            ],
          ],
          'states': [
            _state(
              id: 0,
              eofAcceptRule: 0,
              transitions: [
                _trans(
                  classId: 1,
                  to: 1,
                  tagCmd: 1,
                  lookaheadAcceptRule: 0,
                ),
                _trans(classId: 2, to: 2),
                _trans(classId: 3, to: 2),
              ],
            ),
            _state(
              id: 1,
              acceptRule: 1,
              eofAcceptRule: 1,
              transitions: [
                _trans(classId: 1, to: 2),
                _trans(classId: 2, to: 2),
                _trans(classId: 3, to: 2),
              ],
            ),
            _state(
              id: 2,
              acceptRule: 0,
              eofAcceptRule: 0,
              transitions: [
                _trans(classId: 1, to: 2),
                _trans(classId: 2, to: 2),
                _trans(classId: 3, to: 2),
              ],
            ),
          ],
        };

        expect(
          () => expectValidScannerIrJson(
            jsonEncode(buildProbeCIr(needsMarker: false)),
          ),
          throwsA(
            isA<TestFailure>().having(
              (e) => e.message,
              'message',
              contains('needsMarker'),
            ),
          ),
        );
        expectValidScannerIrJson(jsonEncode(buildProbeCIr(needsMarker: true)));

        // EOF accepting matchEndReg != null rule seeds fallthru[1] = true.
        Map<String, Object?> buildEofSeedIr({
          required bool saveMarker,
          required bool needsMarker,
        }) => {
          'format': 're2dart-ir',
          'version': 1,
          'unicode': true,
          'matchPolicy': 'longestMatch',
          'alphabet': _alphabetForChars([0x61]),
          'registerCount': 1,
          'needsMarker': needsMarker,
          'rules': [
            {
              'id': 0,
              'name': 'r0',
              'matchEndReg': null,
              'captures': <Object?>[],
            },
            {'id': 1, 'name': 'r1', 'matchEndReg': 0, 'captures': <Object?>[]},
          ],
          'startStates': _allStartStates(0),
          'tagCommands': [
            <Object?>[],
            [
              {'op': 'setPos', 'dst': 0},
            ],
          ],
          'states': [
            _state(
              id: 0,
              acceptRule: 0,
              eofAcceptRule: 0,
              saveMarker: saveMarker,
              transitions: [
                _trans(classId: 1, to: 1, tagCmd: 1),
                _trans(classId: 2, to: 2),
              ],
            ),
            _state(
              id: 1,
              eofAcceptRule: 1,
              transitions: [
                _trans(classId: 1, to: 2),
                _trans(classId: 2, to: 2),
              ],
            ),
            _state(
              id: 2,
              acceptRule: 0,
              eofAcceptRule: 0,
              transitions: [
                _trans(classId: 1, to: 2),
                _trans(classId: 2, to: 2),
              ],
            ),
          ],
        };

        expect(
          () => expectValidScannerIrJson(
            jsonEncode(buildEofSeedIr(saveMarker: false, needsMarker: false)),
          ),
          throwsA(
            isA<TestFailure>().having(
              (e) => e.message,
              'message',
              contains('saveMarker'),
            ),
          ),
        );
        expectValidScannerIrJson(
          jsonEncode(buildEofSeedIr(saveMarker: true, needsMarker: true)),
        );

        // Dead transition (to: null) with lookaheadAcceptRule pointing to a
        // matchEndReg != null rule seeds fallthru on its source state.
        Map<String, Object?> buildLookaheadSeedIr({
          required bool saveMarker,
          required bool needsMarker,
        }) => {
          'format': 're2dart-ir',
          'version': 1,
          'unicode': true,
          'matchPolicy': 'longestMatch',
          'alphabet': _alphabetForChars([0x61]),
          'registerCount': 1,
          'needsMarker': needsMarker,
          'rules': [
            {
              'id': 0,
              'name': 'r0',
              'matchEndReg': null,
              'captures': <Object?>[],
            },
            {'id': 1, 'name': 'r1', 'matchEndReg': 0, 'captures': <Object?>[]},
          ],
          'startStates': _allStartStates(0),
          'tagCommands': [
            <Object?>[],
            [
              {'op': 'setPos', 'dst': 0},
            ],
          ],
          'states': [
            _state(
              id: 0,
              acceptRule: 0,
              eofAcceptRule: 0,
              saveMarker: saveMarker,
              transitions: [
                _trans(classId: 1, to: 1, tagCmd: 1),
                _trans(classId: 2, to: 2),
              ],
            ),
            _state(
              id: 1,
              eofAcceptRule: 0,
              transitions: [
                _trans(classId: 1, to: null, lookaheadAcceptRule: 1),
                _trans(classId: 2, to: 2),
              ],
            ),
            _state(
              id: 2,
              acceptRule: 0,
              eofAcceptRule: 0,
              transitions: [
                _trans(classId: 1, to: 2),
                _trans(classId: 2, to: 2),
              ],
            ),
          ],
        };

        expect(
          () => expectValidScannerIrJson(
            jsonEncode(
              buildLookaheadSeedIr(saveMarker: false, needsMarker: false),
            ),
          ),
          throwsA(
            isA<TestFailure>().having(
              (e) => e.message,
              'message',
              contains('saveMarker'),
            ),
          ),
        );
        expectValidScannerIrJson(
          jsonEncode(buildLookaheadSeedIr(saveMarker: true, needsMarker: true)),
        );

        // Negative control: dead lookaheadAcceptRule on matchEndReg != null
        // with NO accepting predecessor does not falsely require needsMarker.
        final deadLaNoPred = <String, Object?>{
          'format': 're2dart-ir',
          'version': 1,
          'unicode': true,
          'matchPolicy': 'longestMatch',
          'alphabet': _alphabetForChars([0x61]),
          'registerCount': 1,
          'needsMarker': false,
          'rules': [
            {
              'id': 0,
              'name': 'r0',
              'matchEndReg': null,
              'captures': <Object?>[],
            },
            {'id': 1, 'name': 'r1', 'matchEndReg': 0, 'captures': <Object?>[]},
          ],
          'startStates': _allStartStates(0),
          'tagCommands': [
            <Object?>[],
            [
              {'op': 'setPos', 'dst': 0},
            ],
          ],
          'states': [
            _state(
              id: 0,
              transitions: [
                _trans(classId: 1, to: 1, tagCmd: 1),
                _trans(classId: 2, to: 2),
              ],
            ),
            _state(
              id: 1,
              eofAcceptRule: 0,
              transitions: [
                _trans(classId: 1, to: null, lookaheadAcceptRule: 1),
                _trans(classId: 2, to: 2),
              ],
            ),
            _state(
              id: 2,
              acceptRule: 0,
              eofAcceptRule: 0,
              transitions: [
                _trans(classId: 1, to: 2),
                _trans(classId: 2, to: 2),
              ],
            ),
          ],
        };
        expectValidScannerIrJson(jsonEncode(deadLaNoPred));
      },
    );

    test(
      'does not enforce matchEndReg fallthrough under leftmostFirst',
      () {
        // leftmostFirst with Probe A shape (accepting -> matchEndReg != null).
        final leftmostProbeA = <String, Object?>{
          'format': 're2dart-ir',
          'version': 1,
          'unicode': true,
          'matchPolicy': 'leftmostFirst',
          'alphabet': _alphabetForChars([0x61, 0x62, 0x63]),
          'registerCount': 1,
          'needsMarker': false,
          'rules': [
            {
              'id': 0,
              'name': 'ab',
              'matchEndReg': null,
              'captures': <Object?>[],
            },
            {
              'id': 1,
              'name': 'a_la_bc',
              'matchEndReg': 0,
              'captures': <Object?>[],
            },
          ],
          'startStates': _allStartStates(0),
          'tagCommands': [
            <Object?>[],
            [
              {'op': 'setPos', 'dst': 0},
            ],
          ],
          'states': [
            _state(
              id: 0,
              transitions: [
                _trans(classId: 2, to: 1),
              ],
            ),
            _state(
              id: 1,
              transitions: [
                _trans(classId: 3, to: 2, tagCmd: 1),
              ],
            ),
            _state(
              id: 2,
              acceptRule: 0,
              eofAcceptRule: 0,
              transitions: [
                _trans(classId: 4, to: 3),
              ],
            ),
            _state(
              id: 3,
              acceptRule: 1,
              eofAcceptRule: 1,
            ),
          ],
        };
        expectValidScannerIrJson(jsonEncode(leftmostProbeA));

        // leftmostFirst with Probe C shape (lookaheadAcceptRule -> matchEndReg).
        final leftmostProbeC = <String, Object?>{
          'format': 're2dart-ir',
          'version': 1,
          'unicode': true,
          'matchPolicy': 'leftmostFirst',
          'alphabet': _alphabetForChars([0x61]),
          'registerCount': 1,
          'needsMarker': false,
          'rules': [
            {
              'id': 0,
              'name': 'r0',
              'matchEndReg': null,
              'captures': <Object?>[],
            },
            {'id': 1, 'name': 'r1', 'matchEndReg': 0, 'captures': <Object?>[]},
          ],
          'startStates': _allStartStates(0),
          'tagCommands': [
            <Object?>[],
            [
              {'op': 'setPos', 'dst': 0},
            ],
          ],
          'states': [
            _state(
              id: 0,
              eofAcceptRule: 0,
              transitions: [
                _trans(
                  classId: 1,
                  to: 1,
                  tagCmd: 1,
                  lookaheadAcceptRule: 0,
                ),
                _trans(classId: 2, to: 2),
              ],
            ),
            _state(
              id: 1,
              acceptRule: 1,
              eofAcceptRule: 1,
              transitions: [
                _trans(classId: 1, to: 2),
                _trans(classId: 2, to: 2),
              ],
            ),
            _state(
              id: 2,
              acceptRule: 0,
              eofAcceptRule: 0,
              transitions: [
                _trans(classId: 1, to: 2),
                _trans(classId: 2, to: 2),
              ],
            ),
          ],
        };
        expectValidScannerIrJson(jsonEncode(leftmostProbeC));
      },
    );

    test(
      'enforces matchEndReg fallthrough under single-rule longestMatch (Probe A and Probe C)',
      () {
        // Single-rule longestMatch (rules.length == 1) with matchEndReg != null
        // must enforce fallthru / saveMarker / needsMarker per PROJECT.md
        // § Architectural Decisions #5.
        Map<String, Object?> buildSingleRuleProbeA({
          required bool saveMarker,
          required bool needsMarker,
        }) => {
          'format': 're2dart-ir',
          'version': 1,
          'unicode': true,
          'matchPolicy': 'longestMatch',
          'alphabet': _alphabetForChars([0x61]),
          'registerCount': 1,
          'needsMarker': needsMarker,
          'rules': [
            {'id': 0, 'name': 'r0', 'matchEndReg': 0, 'captures': <Object?>[]},
          ],
          'startStates': _allStartStates(0),
          'tagCommands': [
            <Object?>[],
            [
              {'op': 'setPos', 'dst': 0},
            ],
          ],
          'states': [
            _state(
              id: 0,
              acceptRule: 0,
              eofAcceptRule: 0,
              saveMarker: saveMarker,
              transitions: [
                _trans(classId: 1, to: 0, tagCmd: 1),
                _trans(classId: 2, to: 0, tagCmd: 1),
              ],
            ),
          ],
        };

        expect(
          () => expectValidScannerIrJson(
            jsonEncode(
              buildSingleRuleProbeA(saveMarker: false, needsMarker: false),
            ),
          ),
          throwsA(
            isA<TestFailure>().having(
              (e) => e.message,
              'message',
              contains('saveMarker'),
            ),
          ),
        );
        expect(
          () => expectValidScannerIrJson(
            jsonEncode(
              buildSingleRuleProbeA(saveMarker: false, needsMarker: true),
            ),
          ),
          throwsA(
            isA<TestFailure>().having(
              (e) => e.message,
              'message',
              contains('saveMarker'),
            ),
          ),
        );
        expect(
          () => expectValidScannerIrJson(
            jsonEncode(
              buildSingleRuleProbeA(saveMarker: true, needsMarker: false),
            ),
          ),
          throwsA(
            isA<TestFailure>().having(
              (e) => e.message,
              'message',
              contains('needsMarker'),
            ),
          ),
        );
        expectValidScannerIrJson(
          jsonEncode(
            buildSingleRuleProbeA(saveMarker: true, needsMarker: true),
          ),
        );

        // Probe C: state 1 is a sink accepting state (`transitions: []`) so
        // `anySaveMarker == false` and Probe C cleanly isolates
        // `anyLookaheadFallback -> needsMarker`.
        Map<String, Object?> buildSingleRuleProbeC({
          required bool needsMarker,
        }) => {
          'format': 're2dart-ir',
          'version': 1,
          'unicode': true,
          'matchPolicy': 'longestMatch',
          'alphabet': _alphabetForChars([0x61]),
          'registerCount': 1,
          'needsMarker': needsMarker,
          'rules': [
            {'id': 0, 'name': 'r0', 'matchEndReg': 0, 'captures': <Object?>[]},
          ],
          'startStates': _allStartStates(0),
          'tagCommands': [
            <Object?>[],
            [
              {'op': 'setPos', 'dst': 0},
            ],
          ],
          'states': [
            _state(
              id: 0,
              eofAcceptRule: 0,
              transitions: [
                _trans(
                  classId: 1,
                  to: 1,
                  tagCmd: 1,
                  lookaheadAcceptRule: 0,
                ),
                _trans(classId: 2, to: 1, tagCmd: 1),
              ],
            ),
            _state(
              id: 1,
              acceptRule: 0,
              eofAcceptRule: 0,
              transitions: const [],
            ),
          ],
        };

        expect(
          () => expectValidScannerIrJson(
            jsonEncode(buildSingleRuleProbeC(needsMarker: false)),
          ),
          throwsA(
            isA<TestFailure>().having(
              (e) => e.message,
              'message',
              allOf(contains('lookahead fallback'), contains('needsMarker')),
            ),
          ),
        );
        expectValidScannerIrJson(
          jsonEncode(buildSingleRuleProbeC(needsMarker: true)),
        );
      },
    );

    test(
      'rejects live matchEndReg != null lookaheadAcceptRule transitioning into fallthru target without saveMarker/needsMarker',
      () {
        Map<String, Object?> buildLiveLaToFallthruIr({
          required bool predAccepts,
          required bool saveMarker,
          required bool needsMarker,
        }) => {
          'format': 're2dart-ir',
          'version': 1,
          'unicode': true,
          'matchPolicy': 'longestMatch',
          'alphabet': _alphabetForChars([0x61, 0x62]), // other=1, a=2, b=3
          'registerCount': 1,
          'needsMarker': needsMarker,
          'rules': [
            {
              'id': 0,
              'name': 'r0',
              'matchEndReg': null,
              'captures': <Object?>[],
            },
            {'id': 1, 'name': 'r1', 'matchEndReg': 0, 'captures': <Object?>[]},
          ],
          'startStates': _allStartStates(0),
          'tagCommands': [
            <Object?>[],
            [
              {'op': 'setPos', 'dst': 0},
            ],
          ],
          'states': [
            _state(
              id: 0,
              acceptRule: predAccepts ? 0 : null,
              eofAcceptRule: predAccepts ? 0 : null,
              saveMarker: saveMarker,
              transitions: [
                _trans(classId: 1, to: 3),
                _trans(classId: 2, to: 1, tagCmd: 1),
                _trans(classId: 3, to: 3),
              ],
            ),
            // State 1 has guaranteed eofAcceptRule and total non-EOF
            // transitions, so it is ONLY fallthru because its live
            // matchEndReg != null lookaheadAcceptRule on 'a' targets fallthru
            // state 2.
            _state(
              id: 1,
              eofAcceptRule: 0,
              transitions: [
                _trans(classId: 1, to: 3),
                _trans(classId: 2, to: 2, lookaheadAcceptRule: 1),
                _trans(classId: 3, to: 3),
              ],
            ),
            _state(
              id: 2,
              transitions: [
                _trans(classId: 3, to: 3),
              ],
            ),
            _state(
              id: 3,
              acceptRule: 0,
              eofAcceptRule: 0,
              transitions: [
                _trans(classId: 1, to: 3),
                _trans(classId: 2, to: 3),
                _trans(classId: 3, to: 3),
              ],
            ),
          ],
        };

        for (final needsMarker in [false, true]) {
          expect(
            () => expectValidScannerIrJson(
              jsonEncode(
                buildLiveLaToFallthruIr(
                  predAccepts: true,
                  saveMarker: false,
                  needsMarker: needsMarker,
                ),
              ),
            ),
            throwsA(
              isA<TestFailure>().having(
                (e) => e.message,
                'message',
                contains('saveMarker'),
              ),
            ),
          );
        }
        expect(
          () => expectValidScannerIrJson(
            jsonEncode(
              buildLiveLaToFallthruIr(
                predAccepts: true,
                saveMarker: true,
                needsMarker: false,
              ),
            ),
          ),
          throwsA(
            isA<TestFailure>().having(
              (e) => e.message,
              'message',
              contains('needsMarker'),
            ),
          ),
        );
        // Even with no accepting predecessor, live LA -> fallthru requires
        // needsMarker: true.
        expect(
          () => expectValidScannerIrJson(
            jsonEncode(
              buildLiveLaToFallthruIr(
                predAccepts: false,
                saveMarker: false,
                needsMarker: false,
              ),
            ),
          ),
          throwsA(
            isA<TestFailure>().having(
              (e) => e.message,
              'message',
              contains('needsMarker'),
            ),
          ),
        );
        expectValidScannerIrJson(
          jsonEncode(
            buildLiveLaToFallthruIr(
              predAccepts: false,
              saveMarker: false,
              needsMarker: true,
            ),
          ),
        );

        final fixed = buildLiveLaToFallthruIr(
          predAccepts: true,
          saveMarker: true,
          needsMarker: true,
        );
        expectValidScannerIrJson(jsonEncode(fixed));
        expect(
          interpretJsonIr(fixed, 'aa', 0),
          equals(const E2eIrMatch(ruleId: 0, start: 0, end: 0)),
        );
        expect(
          interpretJsonIr(fixed, 'aab', 0),
          equals(const E2eIrMatch(ruleId: 0, start: 0, end: 3)),
        );
      },
    );

    test(
      'accepts live matchEndReg != null lookaheadAcceptRule transitioning into non-fallthru target without false positive (Probe E, E2, E3)',
      () {
        // Probe E: unshadowed 2-rule longestMatch scanner:
        //   Rule 0: ab|abc$|abc.+ (dotAll: true, matchEndReg: null)
        //   Rule 1: (?:a|z)(?=bc\b) (matchEndReg: 0)
        // Alphabet classes (classCount = 7):
        //   1 = non-word (\W), 2 = 'a', 3 = 'b', 4 = 'c', 5 = 'z',
        //   6 = other word chars ([0-9A-Z_d-y]).
        final probeEAlphabet = <String, Object?>{
          'classCount': 7,
          'eofClass': 0,
          'ranges': [
            {'start': 0, 'end': 48, 'classId': 1},
            {'start': 48, 'end': 58, 'classId': 6},
            {'start': 58, 'end': 65, 'classId': 1},
            {'start': 65, 'end': 91, 'classId': 6},
            {'start': 91, 'end': 95, 'classId': 1},
            {'start': 95, 'end': 96, 'classId': 6},
            {'start': 96, 'end': 97, 'classId': 1},
            {'start': 97, 'end': 98, 'classId': 2},
            {'start': 98, 'end': 99, 'classId': 3},
            {'start': 99, 'end': 100, 'classId': 4},
            {'start': 100, 'end': 122, 'classId': 6},
            {'start': 122, 'end': 123, 'classId': 5},
            {'start': 123, 'end': 65536, 'classId': 1},
          ],
        };

        Map<String, Object?> buildProbeEIr({
          required bool saveMarker,
          required bool needsMarker,
        }) => {
          'format': 're2dart-ir',
          'version': 1,
          'unicode': true,
          'matchPolicy': 'longestMatch',
          'alphabet': probeEAlphabet,
          'registerCount': 1,
          'needsMarker': needsMarker,
          'rules': [
            {
              'id': 0,
              'name': 'ab_or_abc_plus',
              'matchEndReg': null,
              'captures': <Object?>[],
            },
            {
              'id': 1,
              'name': 'az_la_bc_wb',
              'matchEndReg': 0,
              'captures': <Object?>[],
            },
          ],
          'startStates': _allStartStates(0),
          'tagCommands': [
            <Object?>[],
            [
              {'op': 'setPos', 'dst': 0},
            ],
          ],
          'states': [
            _state(
              id: 0,
              transitions: [
                _trans(classId: 2, to: 1), // 'a'
                _trans(classId: 5, to: 5), // 'z'
              ],
            ),
            _state(
              id: 1,
              transitions: [
                _trans(classId: 3, to: 2, tagCmd: 1), // 'b', reg[0] = 1
              ],
            ),
            _state(
              id: 2,
              acceptRule: 0,
              eofAcceptRule: 0,
              saveMarker: saveMarker,
              transitions: [
                _trans(classId: 4, to: 3), // 'c'
              ],
            ),
            // State 3 ("abc"): guaranteed eofAcceptRule=0 and total transitions
            // into guaranteed sink-loop state 4. Class 1 (\W) carries live
            // lookaheadAcceptRule=1 (matchEndReg=0) -> to: 4 (non-fallthru).
            _state(
              id: 3,
              eofAcceptRule: 0,
              transitions: [
                _trans(classId: 1, to: 4, lookaheadAcceptRule: 1),
                _trans(classId: 2, to: 4),
                _trans(classId: 3, to: 4),
                _trans(classId: 4, to: 4),
                _trans(classId: 5, to: 4),
                _trans(classId: 6, to: 4),
              ],
            ),
            _state(
              id: 4,
              acceptRule: 0,
              eofAcceptRule: 0,
              transitions: [
                for (var c = 1; c <= 6; c++) _trans(classId: c, to: 4),
              ],
            ),
            _state(
              id: 5,
              transitions: [
                _trans(classId: 3, to: 6, tagCmd: 1), // 'b', reg[0] = 1
              ],
            ),
            _state(
              id: 6,
              transitions: [
                _trans(classId: 4, to: 7), // 'c'
              ],
            ),
            _state(
              id: 7,
              eofAcceptRule: 1,
              transitions: [
                _trans(classId: 1, to: null, lookaheadAcceptRule: 1),
              ],
            ),
          ],
        };

        final minimalProbeE = buildProbeEIr(
          saveMarker: false,
          needsMarker: false,
        );
        expectValidScannerIrJson(jsonEncode(minimalProbeE));

        final conservativeProbeE = buildProbeEIr(
          saveMarker: true,
          needsMarker: true,
        );
        expectValidScannerIrJson(jsonEncode(conservativeProbeE));

        // Verify exact runtime execution on Probe E.
        expect(
          interpretJsonIr(minimalProbeE, 'ab', 0),
          equals(const E2eIrMatch(ruleId: 0, start: 0, end: 2)),
        );
        expect(
          interpretJsonIr(minimalProbeE, 'abc', 0),
          equals(const E2eIrMatch(ruleId: 0, start: 0, end: 3)),
        );
        expect(
          interpretJsonIr(minimalProbeE, 'abcd', 0),
          equals(const E2eIrMatch(ruleId: 0, start: 0, end: 4)),
        );
        expect(
          interpretJsonIr(minimalProbeE, 'abc ', 0),
          equals(const E2eIrMatch(ruleId: 0, start: 0, end: 4)),
        );
        expect(
          interpretJsonIr(minimalProbeE, 'zbc ', 0),
          equals(const E2eIrMatch(ruleId: 1, start: 0, end: 1)),
        );
        expect(
          interpretJsonIr(minimalProbeE, 'zbc', 0),
          equals(const E2eIrMatch(ruleId: 1, start: 0, end: 1)),
        );
        expect(interpretJsonIr(minimalProbeE, 'zbcd', 0), isNull);

        // Probe E2: lookahead predecessor -> Case-3 non-fallthru state with
        // needsMarker: false must pass.
        final probeE2 = <String, Object?>{
          'format': 're2dart-ir',
          'version': 1,
          'unicode': true,
          'matchPolicy': 'longestMatch',
          'alphabet': _alphabetForChars([0x61]), // other=1, a=2
          'registerCount': 1,
          'needsMarker': false,
          'rules': [
            {
              'id': 0,
              'name': 'r0',
              'matchEndReg': null,
              'captures': <Object?>[],
            },
            {'id': 1, 'name': 'r1', 'matchEndReg': 0, 'captures': <Object?>[]},
          ],
          'startStates': _allStartStates(0),
          'tagCommands': [
            <Object?>[],
            [
              {'op': 'setPos', 'dst': 0},
            ],
          ],
          'states': [
            _state(
              id: 0,
              eofAcceptRule: 0,
              transitions: [
                _trans(classId: 1, to: 1, tagCmd: 1, lookaheadAcceptRule: 0),
                _trans(classId: 2, to: 2),
              ],
            ),
            _state(
              id: 1,
              eofAcceptRule: 0,
              transitions: [
                _trans(classId: 1, to: 2, lookaheadAcceptRule: 1),
                _trans(classId: 2, to: 2),
              ],
            ),
            _state(
              id: 2,
              acceptRule: 0,
              eofAcceptRule: 0,
              transitions: [
                _trans(classId: 1, to: 2),
                _trans(classId: 2, to: 2),
              ],
            ),
          ],
        };
        expectValidScannerIrJson(jsonEncode(probeE2));

        // Probe E3: cyclic Case-3 state (self-loop with live matchEndReg != null
        // laRule, guaranteed eofAcceptRule, total transitions) must pass with
        // saveMarker: false, needsMarker: false.
        final probeE3 = <String, Object?>{
          'format': 're2dart-ir',
          'version': 1,
          'unicode': true,
          'matchPolicy': 'longestMatch',
          'alphabet': _alphabetForChars([0x61]), // other=1, a=2
          'registerCount': 1,
          'needsMarker': false,
          'rules': [
            {
              'id': 0,
              'name': 'r0',
              'matchEndReg': null,
              'captures': <Object?>[],
            },
            {'id': 1, 'name': 'r1', 'matchEndReg': 0, 'captures': <Object?>[]},
          ],
          'startStates': _allStartStates(0),
          'tagCommands': [
            <Object?>[],
            [
              {'op': 'setPos', 'dst': 0},
            ],
          ],
          'states': [
            _state(
              id: 0,
              acceptRule: 0,
              eofAcceptRule: 0,
              transitions: [
                _trans(classId: 1, to: 2),
                _trans(classId: 2, to: 1, tagCmd: 1),
              ],
            ),
            _state(
              id: 1,
              eofAcceptRule: 0,
              transitions: [
                _trans(classId: 1, to: 1, lookaheadAcceptRule: 1),
                _trans(classId: 2, to: 2),
              ],
            ),
            _state(
              id: 2,
              acceptRule: 0,
              eofAcceptRule: 0,
              transitions: [
                _trans(classId: 1, to: 2),
                _trans(classId: 2, to: 2),
              ],
            ),
          ],
        };
        expectValidScannerIrJson(jsonEncode(probeE3));
      },
    );

    test(
      'saveMarker: true on a matchEndReg != null state still seeds fallthru and enforces acceptRule/eofAcceptRule match',
      () {
        // State 0 -a-> State 1 -b(setPos reg0=1)-> State 2 ("ab", acceptRule: 0)
        //   -c-> State 3 (acceptRule: 1 [matchEndReg=0], eofAcceptRule: 1,
        //   saveMarker: true, total outgoing transitions to guaranteed State 4).
        // Even with saveMarker: true on State 3 and total transitions into
        // guaranteed State 4, State 3 must still be fallthru so State 2 needs
        // saveMarker: true (at EOF on "abc", State 3's saveMarker suppresses
        // EOF and its matchEndReg=1 loses to State 2's end=2).
        Map<String, Object?> buildSaveMarkerMatchEndIr({
          required bool predSaveMarker,
          int state3EofAcceptRule = 1,
        }) => {
          'format': 're2dart-ir',
          'version': 1,
          'unicode': true,
          'matchPolicy': 'longestMatch',
          'alphabet': _alphabetForChars([0x61, 0x62, 0x63]), // a=2, b=3, c=4
          'registerCount': 1,
          'needsMarker': true,
          'rules': [
            {
              'id': 0,
              'name': 'ab_or_long',
              'matchEndReg': null,
              'captures': <Object?>[],
            },
            {
              'id': 1,
              'name': 'a_la_bc',
              'matchEndReg': 0,
              'captures': <Object?>[],
            },
          ],
          'startStates': _allStartStates(0),
          'tagCommands': [
            <Object?>[],
            [
              {'op': 'setPos', 'dst': 0},
            ],
          ],
          'states': [
            _state(
              id: 0,
              transitions: [
                _trans(classId: 2, to: 1),
              ],
            ),
            _state(
              id: 1,
              transitions: [
                _trans(classId: 3, to: 2, tagCmd: 1),
              ],
            ),
            _state(
              id: 2,
              acceptRule: 0,
              eofAcceptRule: 0,
              saveMarker: predSaveMarker,
              transitions: [
                _trans(classId: 4, to: 3),
              ],
            ),
            _state(
              id: 3,
              acceptRule: 1,
              eofAcceptRule: state3EofAcceptRule,
              saveMarker: true,
              transitions: [
                for (var c = 1; c <= 4; c++) _trans(classId: c, to: 4),
              ],
            ),
            _state(
              id: 4,
              acceptRule: 0,
              eofAcceptRule: 0,
              transitions: [
                for (var c = 1; c <= 4; c++) _trans(classId: c, to: 4),
              ],
            ),
          ],
        };

        expect(
          () => expectValidScannerIrJson(
            jsonEncode(buildSaveMarkerMatchEndIr(predSaveMarker: false)),
          ),
          throwsA(
            isA<TestFailure>().having(
              (e) => e.message,
              'message',
              contains('saveMarker'),
            ),
          ),
        );

        final fixed = buildSaveMarkerMatchEndIr(predSaveMarker: true);
        expectValidScannerIrJson(jsonEncode(fixed));
        expect(
          interpretJsonIr(fixed, 'abc', 0),
          equals(const E2eIrMatch(ruleId: 0, start: 0, end: 2)),
        );
        expect(
          interpretJsonIr(fixed, 'abcd', 0),
          equals(const E2eIrMatch(ruleId: 0, start: 0, end: 4)),
        );

        // Schema invariant: acceptRule != null requires eofAcceptRule to match
        // (cannot pair acceptRule: 1 with a distinct guaranteed eofAcceptRule: 0).
        expect(
          () => expectValidScannerIrJson(
            jsonEncode(
              buildSaveMarkerMatchEndIr(
                predSaveMarker: true,
                state3EofAcceptRule: 0,
              ),
            ),
          ),
          throwsA(
            isA<TestFailure>().having(
              (e) => e.message,
              'message',
              contains('eofAcceptRule'),
            ),
          ),
        );
      },
    );

    test(
      'enforces capture group bounds 1..0x7FFF while allowing sparse valid groups (Probe B)',
      () {
        Map<String, Object?> irWithGroup(int group) {
          final ir = _canonicalTwoRuleIr();
          ir['registerCount'] = 2;
          ((ir['rules']! as List)[0] as Map)['captures'] = [
            {'group': group, 'name': 'g', 'startReg': 0, 'endReg': 1},
          ];
          return ir;
        }

        // Sparse valid group and exact 15-bit upper boundary pass and execute.
        expectValidScannerIrJson(jsonEncode(irWithGroup(5)));
        final maxValidIr = irWithGroup(0x7FFF);
        expectValidScannerIrJson(jsonEncode(maxValidIr));
        final maxMatch = interpretJsonIr(maxValidIr, '42', 0);
        expect(maxMatch, isNotNull);
        expect(maxMatch!.captures.length, equals(0x7FFF));
        expect(maxMatch.captures[0x7FFE], equals((0, 2)));

        // Out-of-range group values (< 1 or > 0x7FFF) fail cleanly with
        // TestFailure in expectValidScannerIrJson and FormatException in direct
        // interpretJsonIr (zero OOM).
        for (final badGroup in [0, -1, 0x8000, 1000000000]) {
          expect(
            () => expectValidScannerIrJson(jsonEncode(irWithGroup(badGroup))),
            throwsA(
              isA<TestFailure>().having(
                (e) => e.message,
                'message',
                contains('group'),
              ),
            ),
            reason: 'Should reject capture group $badGroup (outside 1..0x7FFF)',
          );
          expect(
            () => interpretJsonIr(irWithGroup(badGroup), '42', 0),
            throwsFormatException,
            reason:
                'Direct interpretJsonIr should throw FormatException for '
                'capture group $badGroup (zero OOM)',
          );
        }
      },
    );
  });

  // -------------------------------------------------------------------------
  // Group 3: interpretJsonIr & interpretJsonIrString
  // -------------------------------------------------------------------------
  group('3. interpretJsonIr & interpretJsonIrString', () {
    test('executes canonical 2-rule IR across number, ws, and unmatched', () {
      final ir = _canonicalTwoRuleIr();

      final numMatch = interpretJsonIr(ir, '423 abc', 0);
      expect(
        numMatch,
        equals(
          const E2eIrMatch(
            ruleId: 0,
            start: 0,
            end: 3,
            captures: [(0, 3)],
          ),
        ),
      );
      expect(numMatch!.captureText('423 abc', 1), equals('423'));

      final wsMatch = interpretJsonIr(ir, '423 \t\n7', 3);
      expect(wsMatch, equals(const E2eIrMatch(ruleId: 1, start: 3, end: 6)));

      final eofNum = interpretJsonIr(ir, 'x99', 1);
      expect(
        eofNum,
        equals(
          const E2eIrMatch(ruleId: 0, start: 1, end: 3, captures: [(1, 3)]),
        ),
      );

      expect(interpretJsonIr(ir, 'abc', 0), isNull);
    });

    test('interpretJsonIrString parses JSON and matches identically', () {
      final jsonStr = jsonEncode(_canonicalTwoRuleIr());
      final match = interpretJsonIrString(jsonStr, '1234', 0);
      expect(
        match,
        equals(
          const E2eIrMatch(ruleId: 0, start: 0, end: 4, captures: [(0, 4)]),
        ),
      );
    });

    test('handles empty match at start == 0 and start == input.length', () {
      // Matches empty string at EOF via eofAcceptRule.
      final ir = <String, Object?>{
        'format': 're2dart-ir',
        'version': 1,
        'unicode': true,
        'matchPolicy': 'leftmostFirst',
        'alphabet': {
          'classCount': 2,
          'eofClass': 0,
          'ranges': [
            {'start': 0, 'end': 65536, 'classId': 1},
          ],
        },
        'registerCount': 0,
        'needsMarker': false,
        'rules': [
          {
            'id': 0,
            'name': 'eof',
            'matchEndReg': null,
            'captures': <Object?>[],
          },
        ],
        'startStates': _allStartStates(0),
        'tagCommands': [<Object?>[]],
        'states': [_state(id: 0, eofAcceptRule: 0)],
      };
      expectValidScannerIrJson(jsonEncode(ir));
      expect(
        interpretJsonIr(ir, '', 0),
        equals(const E2eIrMatch(ruleId: 0, start: 0, end: 0)),
      );
      expect(
        interpretJsonIr(ir, 'abc', 3),
        equals(const E2eIrMatch(ruleId: 0, start: 3, end: 3)),
      );
      expect(interpretJsonIr(ir, 'abc', 1), isNull);
    });

    test(
      'selects all 5 startStates accurately including CRLF, /iu word chars, and lead surrogates',
      () {
        Map<String, Object?> makeContextIr({
          required bool unicode,
          bool? iuWordBoundary,
        }) => <String, Object?>{
          'format': 're2dart-ir',
          'version': 1,
          'unicode': unicode,
          'unicodeIgnoreCaseWordBoundary': ?iuWordBoundary,
          'matchPolicy': 'longestMatch',
          'alphabet': {
            'classCount': 2,
            'eofClass': 0,
            'ranges': [
              {'start': 0, 'end': 65536, 'classId': 1},
            ],
          },
          'registerCount': 0,
          'needsMarker': false,
          'rules': [
            for (var i = 0; i < 5; i++)
              {
                'id': i,
                'name': 'ctx$i',
                'matchEndReg': null,
                'captures': <Object?>[],
              },
          ],
          'startStates': {
            'startOfInput': 0,
            'afterLineTerminator': 1,
            'afterWord': 2,
            'afterLeadSurrogate': 3,
            'afterNonWord': 4,
          },
          'tagCommands': [<Object?>[]],
          'states': [
            for (var i = 0; i < 5; i++)
              _state(id: i, acceptRule: i, eofAcceptRule: i),
          ],
        };

        final irU = makeContextIr(unicode: true);
        expectValidScannerIrJson(jsonEncode(irU));

        expect(interpretJsonIr(irU, 'x', 0)!.ruleId, equals(0)); // startOfInput
        expect(interpretJsonIr(irU, '\nx', 1)!.ruleId, equals(1)); // \n
        expect(
          interpretJsonIr(irU, '\r\n', 1)!.ruleId,
          equals(1),
        ); // \r before \n
        expect(interpretJsonIr(irU, '\u2028x', 1)!.ruleId, equals(1)); // LS
        expect(interpretJsonIr(irU, '\u2029x', 1)!.ruleId, equals(1)); // PS
        expect(interpretJsonIr(irU, 'a!', 1)!.ruleId, equals(2)); // afterWord
        expect(interpretJsonIr(irU, '_!', 1)!.ruleId, equals(2)); // _
        expect(interpretJsonIr(irU, '9!', 1)!.ruleId, equals(2)); // digit
        // Lone lead surrogate followed by 'x' -> afterLeadSurrogate (3).
        expect(interpretJsonIr(irU, '\uD83Dx', 1)!.ruleId, equals(3));
        expect(
          interpretJsonIr(irU, '!x', 1)!.ruleId,
          equals(4),
        ); // afterNonWord

        // /iu extra word chars: U+017F (ſ) and U+212A (K).
        expect(interpretJsonIr(irU, '\u017Fx', 1)!.ruleId, equals(4));
        expect(interpretJsonIr(irU, '\u212Ax', 1)!.ruleId, equals(4));
        expect(
          interpretJsonIr(
            irU,
            '\u017Fx',
            1,
            unicodeIgnoreCaseWordBoundary: true,
          )!.ruleId,
          equals(2),
        );
        final irIu = makeContextIr(unicode: true, iuWordBoundary: true);
        expect(interpretJsonIr(irIu, '\u017Fx', 1)!.ruleId, equals(2));
        expect(interpretJsonIr(irIu, '\u212Ax', 1)!.ruleId, equals(2));

        // unicode: false never uses afterLeadSurrogate or /iu word chars.
        final irNonU = makeContextIr(unicode: false, iuWordBoundary: true);
        expect(interpretJsonIr(irNonU, '\uD83Dx', 1)!.ruleId, equals(4));
        expect(interpretJsonIr(irNonU, '\u017Fx', 1)!.ruleId, equals(4));
      },
    );

    test(
      'sticky mid-surrogate step-back: succeeds, falls back, and respects flag',
      () {
        // Surrogate pair '😀' = U+D83D (55357), U+DE00 (56832).
        // Rule 0 matches the full pair [\uD83D][\uDE00].
        final pairIr = <String, Object?>{
          'format': 're2dart-ir',
          'version': 1,
          'unicode': true,
          'matchPolicy': 'leftmostFirst',
          'alphabet': _alphabetForChars([0xD83D, 0xDE00]),
          'registerCount': 0,
          'needsMarker': false,
          'rules': [
            {
              'id': 0,
              'name': 'emoji',
              'matchEndReg': null,
              'captures': <Object?>[],
            },
          ],
          'startStates': _allStartStates(0),
          'tagCommands': [<Object?>[]],
          'states': [
            _state(id: 0, transitions: [_trans(classId: 2, to: 1)]),
            _state(id: 1, transitions: [_trans(classId: 3, to: 2)]),
            _state(id: 2, acceptRule: 0, eofAcceptRule: 0),
          ],
        };
        expectValidScannerIrJson(jsonEncode(pairIr));

        // Step-back succeeds: starting at 1 steps back to 0 and matches [0, 2).
        expect(
          interpretJsonIr(pairIr, '😀', 1),
          equals(const E2eIrMatch(ruleId: 0, start: 0, end: 2)),
        );
        // Disabled step-back: starting at 1 fails to match [\uD83D][\uDE00].
        expect(
          interpretJsonIr(pairIr, '😀', 1, stickySurrogateStepBack: false),
          isNull,
        );
        // Non-unicode: never steps back.
        final nonUnicodeIr = Map<String, Object?>.of(pairIr)
          ..['unicode'] = false;
        expect(interpretJsonIr(nonUnicodeIr, '😀', 1), isNull);

        // Step-back fails at start-1 -> falls back to start (matches only from
        // afterLeadSurrogate context, i.e., start == 1, not startOfInput).
        final fallbackIr = <String, Object?>{
          'format': 're2dart-ir',
          'version': 1,
          'unicode': true,
          'matchPolicy': 'leftmostFirst',
          'alphabet': {
            'classCount': 2,
            'eofClass': 0,
            'ranges': [
              {'start': 0, 'end': 65536, 'classId': 1},
            ],
          },
          'registerCount': 0,
          'needsMarker': false,
          'rules': [
            {
              'id': 0,
              'name': 'onlyAfterLead',
              'matchEndReg': null,
              'captures': <Object?>[],
            },
          ],
          'startStates': {
            'startOfInput': 0,
            'afterLineTerminator': 0,
            'afterWord': 0,
            'afterLeadSurrogate': 1,
            'afterNonWord': 0,
          },
          'tagCommands': [<Object?>[]],
          'states': [
            _state(id: 0),
            _state(id: 1, acceptRule: 0, eofAcceptRule: 0),
          ],
        };
        expect(
          interpretJsonIr(fallbackIr, '😀', 1),
          equals(const E2eIrMatch(ruleId: 0, start: 1, end: 1)),
        );
      },
    );

    test('start-state saveMarker records fallback match before main loop', () {
      // Matches (?:ab)? with start state 0 saving empty match before trying 'a'.
      final ir = <String, Object?>{
        'format': 're2dart-ir',
        'version': 1,
        'unicode': true,
        'matchPolicy': 'longestMatch',
        'alphabet': _alphabetForChars([0x61, 0x62]), // 'a'=2, 'b'=3
        'registerCount': 0,
        'needsMarker': true,
        'rules': [
          {
            'id': 0,
            'name': 'opt',
            'matchEndReg': null,
            'captures': <Object?>[],
          },
        ],
        'startStates': _allStartStates(0),
        'tagCommands': [<Object?>[]],
        'states': [
          _state(
            id: 0,
            acceptRule: 0,
            eofAcceptRule: 0,
            saveMarker: true,
            transitions: [_trans(classId: 2, to: 1)],
          ),
          _state(id: 1, transitions: [_trans(classId: 3, to: 2)]),
          _state(id: 2, acceptRule: 0, eofAcceptRule: 0),
        ],
      };
      expectValidScannerIrJson(jsonEncode(ir));
      // 'a' transitions to dead state 1 -> falls back to start-state marker [0, 0).
      expect(
        interpretJsonIr(ir, 'ax', 0),
        equals(const E2eIrMatch(ruleId: 0, start: 0, end: 0)),
      );
      expect(
        interpretJsonIr(ir, 'ab', 0),
        equals(const E2eIrMatch(ruleId: 0, start: 0, end: 2)),
      );
    });

    test(
      'EOF guard on saveMarker state skips eofTagCmd (DCE-zeroed and distinct eofTagCmd)',
      () {
        // State 0 --'a'(setPos r0=0)--> State 1 --'a'(setPos r1=1)-->
        // State 2 (saveMarker=true, acceptRule=0, finalTagCmd=2).
        // On entering state 2 at pos=2, recordCandidate clones live regs
        // [0, 1, -1] and executes cmd 2 [copy(r2, r1), copy(r1, r0), setPos(r0)]
        // producing bestRegs=[2, 0, 1] -> capture (0, 1), while live regs remain
        // [0, 1, -1].
        // - With Pass-8 DCE-zeroed eofTagCmd=0: if `!finalState.saveMarker` were
        //   absent at EOF, bestRegs would be overwritten with unfinalized live
        //   regs [0, 1, -1], turning capture (0, 1) into null!
        // - With distinct eofTagCmd=4 [setPos(r1), setPos(r2)]: if the guard were
        //   absent at EOF, bestRegs would be overwritten with capture (2, 2)!
        Map<String, Object?> makeSaveMarkerEofIr({required int eofTagCmd}) =>
            <String, Object?>{
              'format': 're2dart-ir',
              'version': 1,
              'unicode': true,
              'matchPolicy': 'longestMatch',
              'alphabet': _alphabetForChars([0x61]), // 'a'=2
              'registerCount': 3,
              'needsMarker': true,
              'rules': [
                {
                  'id': 0,
                  'name': 'shift',
                  'matchEndReg': null,
                  'captures': [
                    {'group': 1, 'name': 'c', 'startReg': 1, 'endReg': 2},
                  ],
                },
              ],
              'startStates': _allStartStates(0),
              'tagCommands': [
                <Object?>[],
                [
                  {'op': 'setPos', 'dst': 0}, // pos=0 -> r0=0
                ],
                [
                  {'op': 'copy', 'dst': 2, 'src': 1}, // r2=1
                  {'op': 'copy', 'dst': 1, 'src': 0}, // r1=0
                  {'op': 'setPos', 'dst': 0}, // r0=2
                ],
                [
                  {'op': 'setPos', 'dst': 1}, // pos=1 -> r1=1
                ],
                [
                  {'op': 'setPos', 'dst': 1}, // pos=2 -> r1=2
                  {'op': 'setPos', 'dst': 2}, // pos=2 -> r2=2
                ],
              ],
              'states': [
                _state(
                  id: 0,
                  transitions: [_trans(classId: 2, to: 1, tagCmd: 1)],
                ),
                _state(
                  id: 1,
                  transitions: [_trans(classId: 2, to: 2, tagCmd: 3)],
                ),
                _state(
                  id: 2,
                  acceptRule: 0,
                  finalTagCmd: 2,
                  eofAcceptRule: 0,
                  eofTagCmd: eofTagCmd,
                  saveMarker: true,
                ),
              ],
            };

        const expectedMatch = E2eIrMatch(
          ruleId: 0,
          start: 0,
          end: 2,
          captures: [(0, 1)],
          namedCaptures: {'c': (0, 1)},
        );

        final dceZeroedIr = makeSaveMarkerEofIr(eofTagCmd: 0);
        expectValidScannerIrJson(jsonEncode(dceZeroedIr));
        expect(interpretJsonIr(dceZeroedIr, 'aa', 0), equals(expectedMatch));

        final distinctEofIr = makeSaveMarkerEofIr(eofTagCmd: 4);
        expectValidScannerIrJson(jsonEncode(distinctEofIr));
        expect(interpretJsonIr(distinctEofIr, 'aa', 0), equals(expectedMatch));
      },
    );

    test(
      'explicit dead arc (to == null, lookaheadAcceptRule == null) finalizes non-saveMarker state and skips EOF',
      () {
        final ir = <String, Object?>{
          'format': 're2dart-ir',
          'version': 1,
          'unicode': true,
          'matchPolicy': 'longestMatch',
          'alphabet': _alphabetForChars([0x61, 0x62]), // a=2, b=3
          'registerCount': 2,
          'needsMarker': false,
          'rules': [
            {
              'id': 0,
              'name': 'aOnly',
              'matchEndReg': null,
              'captures': [
                {'group': 1, 'name': null, 'startReg': 0, 'endReg': 1},
              ],
            },
          ],
          'startStates': _allStartStates(0),
          'tagCommands': [
            <Object?>[],
            [
              {'op': 'setPos', 'dst': 0},
            ],
            [
              {'op': 'setPos', 'dst': 1},
            ],
            [
              // Distinct eofTagCmd that would fail if executed after dead arc.
              {'op': 'setNeg', 'dst': 1},
            ],
          ],
          'states': [
            _state(id: 0, transitions: [_trans(classId: 2, to: 1, tagCmd: 1)]),
            _state(
              id: 1,
              acceptRule: 0,
              finalTagCmd: 2,
              eofAcceptRule: 0,
              eofTagCmd: 3,
              transitions: [_trans(classId: 3, to: null)],
            ),
          ],
        };
        expectValidScannerIrJson(jsonEncode(ir));
        expect(
          interpretJsonIr(ir, 'ab', 0),
          equals(
            const E2eIrMatch(ruleId: 0, start: 0, end: 1, captures: [(0, 1)]),
          ),
        );
      },
    );

    test(
      'pre-step lookaheadAcceptRule runs BEFORE consuming tagCmd and preserves snapshot',
      () {
        // State 0 --'a' (set r0=0)--> State 1 --'b' (lookahead rule 0 with setPos(r1),
        //   consuming tagCmd clobbers r0=-1, to: 2)--> State 2 (dead on 'x').
        final ir = <String, Object?>{
          'format': 're2dart-ir',
          'version': 1,
          'unicode': true,
          'matchPolicy': 'longestMatch',
          'alphabet': _alphabetForChars([0x61, 0x62]), // 'a'=2, 'b'=3
          'registerCount': 2,
          'needsMarker': true,
          'rules': [
            {
              'id': 0,
              'name': 'la',
              'matchEndReg': null,
              'captures': [
                {'group': 1, 'name': null, 'startReg': 0, 'endReg': 1},
              ],
            },
          ],
          'startStates': _allStartStates(0),
          'tagCommands': [
            <Object?>[],
            [
              {'op': 'setPos', 'dst': 0},
            ],
            [
              {'op': 'setPos', 'dst': 1},
            ],
            [
              {'op': 'setNeg', 'dst': 0},
            ],
          ],
          'states': [
            _state(id: 0, transitions: [_trans(classId: 2, to: 1, tagCmd: 1)]),
            _state(
              id: 1,
              transitions: [
                _trans(
                  classId: 3,
                  to: 2,
                  tagCmd: 3,
                  lookaheadAcceptRule: 0,
                  lookaheadTagCmd: 2,
                ),
              ],
            ),
            _state(id: 2),
          ],
        };
        expectValidScannerIrJson(jsonEncode(ir));
        final match = interpretJsonIr(ir, 'ab', 0);
        expect(
          match,
          equals(
            const E2eIrMatch(ruleId: 0, start: 0, end: 1, captures: [(0, 1)]),
          ),
        );
      },
    );

    test(
      'dead arc (to == null) with lookaheadAcceptRule skips state acceptRule and EOF',
      () {
        final ir = <String, Object?>{
          'format': 're2dart-ir',
          'version': 1,
          'unicode': true,
          'matchPolicy': 'longestMatch',
          'alphabet': _alphabetForChars([0x61, 0x62]), // 'a'=2, 'b'=3
          'registerCount': 0,
          'needsMarker': false,
          'rules': [
            {
              'id': 0,
              'name': 'la',
              'matchEndReg': null,
              'captures': <Object?>[],
            },
          ],
          'startStates': _allStartStates(0),
          'tagCommands': [<Object?>[]],
          'states': [
            _state(id: 0, transitions: [_trans(classId: 2, to: 1)]),
            _state(
              id: 1,
              transitions: [
                _trans(classId: 3, to: null, lookaheadAcceptRule: 0),
              ],
            ),
          ],
        };
        expectValidScannerIrJson(jsonEncode(ir));
        expect(
          interpretJsonIr(ir, 'ab', 0),
          equals(const E2eIrMatch(ruleId: 0, start: 0, end: 1)),
        );
        // Reaching EOF on state 1 (eofAcceptRule == null) returns null.
        expect(interpretJsonIr(ir, 'a', 0), isNull);
      },
    );

    test(
      'longestMatch competing matchEndReg picks longest effective end and preserves bestRegs',
      () {
        // Rule 0: ab(?=c)  -> matchEndReg = 0 (set to 2), capture = (1, 2) = "b"
        // Rule 1: a(?=bcd) -> matchEndReg = 0 (set to 1), capture = (0, 1) = "a"
        // On "abcd": at pos=3 rule 0 accepts with candEnd=2 (capture r1=1, r2=2);
        // at pos=4 rule 1 accepts with candEnd=1 and tries to overwrite r1=0, r2=1.
        // Rule 0 MUST win with end=2 AND captures=[(1, 2)] intact!
        final ir = <String, Object?>{
          'format': 're2dart-ir',
          'version': 1,
          'unicode': true,
          'matchPolicy': 'longestMatch',
          'alphabet': _alphabetForChars([
            0x61,
            0x62,
            0x63,
            0x64,
          ]), // a=2,b=3,c=4,d=5
          'registerCount': 3,
          'needsMarker': true,
          'rules': [
            {
              'id': 0,
              'name': 'ab_la_c',
              'matchEndReg': 0,
              'captures': [
                {'group': 1, 'name': 'g', 'startReg': 1, 'endReg': 2},
              ],
            },
            {
              'id': 1,
              'name': 'a_la_bcd',
              'matchEndReg': 0,
              'captures': [
                {'group': 1, 'name': 'g', 'startReg': 1, 'endReg': 2},
              ],
            },
          ],
          'startStates': _allStartStates(0),
          'tagCommands': [
            <Object?>[],
            [
              {'op': 'setPos', 'dst': 1}, // pos=1 -> r1=1
            ],
            [
              {'op': 'setPos', 'dst': 0}, // pos=2 -> r0=2
              {'op': 'setPos', 'dst': 2}, // pos=2 -> r2=2
            ],
            [
              // Losing candidate at pos=4 sets r0=1 via copy and clobbers r1/r2.
              {'op': 'copy', 'dst': 0, 'src': 1}, // r0=1
              {'op': 'setPos', 'dst': 2}, // r2=4 (would corrupt if not cloned!)
            ],
          ],
          'states': [
            _state(id: 0, transitions: [_trans(classId: 2, to: 1)]), // 'a'
            _state(
              id: 1,
              transitions: [
                _trans(classId: 3, to: 2, tagCmd: 1),
              ], // 'b' at pos=1
            ),
            _state(
              id: 2,
              transitions: [
                _trans(classId: 4, to: 3, tagCmd: 2),
              ], // 'c' at pos=2
            ),
            _state(
              id: 3,
              acceptRule: 0,
              eofAcceptRule: 0,
              saveMarker: true,
              transitions: [_trans(classId: 5, to: 4)], // 'd'
            ),
            _state(
              id: 4,
              acceptRule: 1,
              finalTagCmd: 3,
              eofAcceptRule: 1,
              eofTagCmd: 3,
            ),
          ],
        };
        expectValidScannerIrJson(jsonEncode(ir));
        final match = interpretJsonIr(ir, 'abcd', 0);
        expect(
          match,
          equals(
            const E2eIrMatch(
              ruleId: 0,
              start: 0,
              end: 2,
              captures: [(1, 2)],
              namedCaptures: {'g': (1, 2)},
            ),
          ),
        );
      },
    );

    test('longestMatch matchEndReg equal-end tie breaks by lower ruleId', () {
      // Rule 1 accepts first at pos=2 with candEnd=1; Rule 0 accepts later at
      // pos=3 with candEnd=1 -> Rule 0 wins because 0 < 1.
      final ir = <String, Object?>{
        'format': 're2dart-ir',
        'version': 1,
        'unicode': true,
        'matchPolicy': 'longestMatch',
        'alphabet': _alphabetForChars([0x61, 0x62, 0x63]), // a=2, b=3, c=4
        'registerCount': 1,
        'needsMarker': true,
        'rules': [
          {'id': 0, 'name': 'r0', 'matchEndReg': 0, 'captures': <Object?>[]},
          {'id': 1, 'name': 'r1', 'matchEndReg': 0, 'captures': <Object?>[]},
        ],
        'startStates': _allStartStates(0),
        'tagCommands': [
          <Object?>[],
          [
            {'op': 'setPos', 'dst': 0}, // at pos=1
          ],
        ],
        'states': [
          _state(id: 0, transitions: [_trans(classId: 2, to: 1)]),
          _state(id: 1, transitions: [_trans(classId: 3, to: 2, tagCmd: 1)]),
          _state(
            id: 2,
            acceptRule: 1,
            eofAcceptRule: 1,
            saveMarker: true,
            transitions: [_trans(classId: 4, to: 3)],
          ),
          _state(id: 3, acceptRule: 0, eofAcceptRule: 0),
        ],
      };
      expectValidScannerIrJson(jsonEncode(ir));
      expect(
        interpretJsonIr(ir, 'abc', 0),
        equals(const E2eIrMatch(ruleId: 0, start: 0, end: 1)),
      );
    });

    test(
      'leftmostFirst unconditionally overwrites earlier longer match with later higher-priority shorter match',
      () {
        // Models `a(?=bc)|ab` on "abc": at pos=2 rule 0 saves candEnd=2 (r0=2);
        // at pos=3 rule 0 accepts with matchEndReg=r0=1 -> MUST overwrite to [0, 1).
        final ir = <String, Object?>{
          'format': 're2dart-ir',
          'version': 1,
          'unicode': true,
          'matchPolicy': 'leftmostFirst',
          'alphabet': _alphabetForChars([0x61, 0x62, 0x63]), // a=2, b=3, c=4
          'registerCount': 2,
          'needsMarker': true,
          'rules': [
            {'id': 0, 'name': 'alt', 'matchEndReg': 0, 'captures': <Object?>[]},
          ],
          'startStates': _allStartStates(0),
          'tagCommands': [
            <Object?>[],
            [
              {'op': 'setPos', 'dst': 1}, // pos=1 -> r1=1
            ],
            [
              {'op': 'setPos', 'dst': 0}, // pos=2 -> r0=2
            ],
            [
              {'op': 'copy', 'dst': 0, 'src': 1}, // r0=1
            ],
          ],
          'states': [
            _state(id: 0, transitions: [_trans(classId: 2, to: 1)]),
            _state(id: 1, transitions: [_trans(classId: 3, to: 2, tagCmd: 1)]),
            _state(
              id: 2,
              acceptRule: 0,
              finalTagCmd: 2,
              eofAcceptRule: 0,
              eofTagCmd: 2,
              saveMarker: true,
              transitions: [_trans(classId: 4, to: 3)],
            ),
            _state(
              id: 3,
              acceptRule: 0,
              finalTagCmd: 3,
              eofAcceptRule: 0,
              eofTagCmd: 3,
            ),
          ],
        };
        expectValidScannerIrJson(jsonEncode(ir));
        final actual = interpretJsonIr(ir, 'abc', 0);
        expect(actual, equals(const E2eIrMatch(ruleId: 0, start: 0, end: 1)));
        expectMatchesRegExpOracle(r'a(?=bc)|ab', 'abc', 0, actual);
      },
    );

    test(
      'sequential swap tagCommands, setNeg, unsorted captures, and unmatched namedCaptures',
      () {
        // Sets r0=0, r1=1, swaps r0/r1 via temp r2, sets r3=-1 (unmatched),
        // r4=2 (empty capture (2,2)). Captures listed out of order (group 3, 1, 2).
        final ir = <String, Object?>{
          'format': 're2dart-ir',
          'version': 1,
          'unicode': true,
          'matchPolicy': 'longestMatch',
          'alphabet': _alphabetForChars([0x61]), // a=2
          'registerCount': 5,
          'needsMarker': false,
          'rules': [
            {
              'id': 0,
              'name': 'caps',
              'matchEndReg': null,
              'captures': [
                {'group': 3, 'name': 'emp', 'startReg': 4, 'endReg': 4},
                {'group': 1, 'name': 'swapped', 'startReg': 1, 'endReg': 0},
                {'group': 2, 'name': 'unmatched', 'startReg': 3, 'endReg': 3},
              ],
            },
          ],
          'startStates': _allStartStates(0),
          'tagCommands': [
            <Object?>[],
            [
              {'op': 'setPos', 'dst': 0}, // pos=0 -> r0=0
            ],
            [
              {'op': 'setPos', 'dst': 1}, // pos=1 -> r1=1
              {'op': 'copy', 'dst': 2, 'src': 0}, // r2=0
              {'op': 'copy', 'dst': 0, 'src': 1}, // r0=1
              {'op': 'copy', 'dst': 1, 'src': 2}, // r1=0
              {'op': 'setNeg', 'dst': 3}, // r3=-1
            ],
            [
              {'op': 'setPos', 'dst': 4}, // pos=2 -> r4=2
            ],
          ],
          'states': [
            _state(id: 0, transitions: [_trans(classId: 2, to: 1, tagCmd: 1)]),
            _state(id: 1, transitions: [_trans(classId: 2, to: 2, tagCmd: 2)]),
            _state(
              id: 2,
              acceptRule: 0,
              finalTagCmd: 3,
              eofAcceptRule: 0,
              eofTagCmd: 3,
            ),
          ],
        };
        expectValidScannerIrJson(jsonEncode(ir));
        final match = interpretJsonIr(ir, 'aa', 0);
        expect(
          match,
          equals(
            const E2eIrMatch(
              ruleId: 0,
              start: 0,
              end: 2,
              captures: [(0, 1), null, (2, 2)],
              namedCaptures: {
                'swapped': (0, 1),
                'unmatched': null,
                'emp': (2, 2),
              },
            ),
          ),
        );
      },
    );

    test('throws RangeError on negative or out-of-bounds start', () {
      final ir = _canonicalTwoRuleIr();
      expect(() => interpretJsonIr(ir, 'abc', -1), throwsRangeError);
      expect(() => interpretJsonIr(ir, 'abc', 4), throwsRangeError);
    });

    test(
      'throws FormatException on invalid JSON string or non-object JSON',
      () {
        expect(
          () => interpretJsonIrString('{bad', 'abc', 0),
          throwsFormatException,
        );
        expect(
          () => interpretJsonIrString('[1,2]', 'abc', 0),
          throwsFormatException,
        );
      },
    );

    test(
      'throws StateError when accepting rule has unset matchEndReg == -1',
      () {
        final ir = <String, Object?>{
          'format': 're2dart-ir',
          'version': 1,
          'unicode': true,
          'matchPolicy': 'longestMatch',
          'alphabet': {
            'classCount': 2,
            'eofClass': 0,
            'ranges': [
              {'start': 0, 'end': 65536, 'classId': 1},
            ],
          },
          'registerCount': 1,
          'needsMarker': false,
          'rules': [
            {'id': 0, 'name': 'r0', 'matchEndReg': 0, 'captures': <Object?>[]},
          ],
          'startStates': _allStartStates(0),
          'tagCommands': [<Object?>[]],
          'states': [_state(id: 0, acceptRule: 0, eofAcceptRule: 0)],
        };
        expect(() => interpretJsonIr(ir, '', 0), throwsStateError);
        final irLf = Map<String, Object?>.of(ir)
          ..['matchPolicy'] = 'leftmostFirst';
        expect(() => interpretJsonIr(irLf, '', 0), throwsStateError);
      },
    );

    test(
      'multi-rule longestMatch updates same-rule greedy lookahead captures (candRule <= bestRule)',
      () {
        // Rule 0: a(?=(?<bs>b+)) with matchEndReg=0, capture 'bs'=(r1, r2)
        // Rule 1: abxy (matchEndReg=null)
        final ir = <String, Object?>{
          'format': 're2dart-ir',
          'version': 1,
          'unicode': true,
          'matchPolicy': 'longestMatch',
          'alphabet': _alphabetForChars([
            0x61, // 'a' = 2
            0x62, // 'b' = 3
            0x78, // 'x' = 4
            0x79, // 'y' = 5
          ]),
          'registerCount': 3,
          'needsMarker': true,
          'rules': [
            {
              'id': 0,
              'name': 'a_la_bs',
              'matchEndReg': 0,
              'captures': [
                {'group': 1, 'name': 'bs', 'startReg': 1, 'endReg': 2},
              ],
            },
            {
              'id': 1,
              'name': 'abxy',
              'matchEndReg': null,
              'captures': <Object?>[],
            },
          ],
          'startStates': _allStartStates(0),
          'tagCommands': [
            <Object?>[],
            [
              {'op': 'setPos', 'dst': 0}, // pos=1 -> matchEnd=1
              {'op': 'setPos', 'dst': 1}, // pos=1 -> bs.start=1
            ],
            [
              {'op': 'setPos', 'dst': 2}, // bs.end=currentPos
            ],
          ],
          'states': [
            _state(id: 0, transitions: [_trans(classId: 2, to: 1)]), // 'a'
            _state(
              id: 1,
              transitions: [_trans(classId: 3, to: 2, tagCmd: 1)], // 'b'
            ),
            _state(
              id: 2,
              acceptRule: 0,
              finalTagCmd: 2,
              eofAcceptRule: 0,
              eofTagCmd: 0,
              saveMarker: true,
              transitions: [
                _trans(classId: 3, to: 3), // more 'b'
                _trans(classId: 4, to: 4), // 'x' toward Rule 1
              ],
            ),
            _state(
              id: 3,
              acceptRule: 0,
              finalTagCmd: 2,
              eofAcceptRule: 0,
              eofTagCmd: 0,
              saveMarker: true,
              transitions: [_trans(classId: 3, to: 3)],
            ),
            _state(id: 4, transitions: [_trans(classId: 5, to: 5)]), // 'y'
            _state(id: 5, acceptRule: 1, eofAcceptRule: 1),
          ],
        };
        expectValidScannerIrJson(jsonEncode(ir));

        // On "abbb": Rule 0 must extend capture 'bs' across all 3 'b's to (1, 4).
        final abbb = interpretJsonIr(ir, 'abbb', 0);
        expect(
          abbb,
          equals(
            const E2eIrMatch(
              ruleId: 0,
              start: 0,
              end: 1,
              captures: [(1, 4)],
              namedCaptures: {'bs': (1, 4)},
            ),
          ),
        );
        expectMatchesRegExpOracle(r'a(?=(?<bs>b+))', 'abbb', 0, abbb);

        // On "abxy": Rule 1 has candEnd=4 > 1 and wins.
        expect(
          interpretJsonIr(ir, 'abxy', 0),
          equals(const E2eIrMatch(ruleId: 1, start: 0, end: 4)),
        );

        // On "abx": Rule 1 falls through at state 4, falling back to Rule 0 (1, 2).
        expect(
          interpretJsonIr(ir, 'abx', 0),
          equals(
            const E2eIrMatch(
              ruleId: 0,
              start: 0,
              end: 1,
              captures: [(1, 2)],
              namedCaptures: {'bs': (1, 2)},
            ),
          ),
        );
      },
    );

    test(
      'single-rule longestMatch with matchEndReg updates lookahead captures like dart:core RegExp',
      () {
        // 1. Models single-rule `a(?=(b+c)|b)` across "ab", "abb", "abc", "abbc".
        final irAlt = <String, Object?>{
          'format': 're2dart-ir',
          'version': 1,
          'unicode': true,
          'matchPolicy': 'longestMatch',
          'alphabet': _alphabetForChars([0x61, 0x62, 0x63]), // a=2, b=3, c=4
          'registerCount': 3,
          'needsMarker': true,
          'rules': [
            {
              'id': 0,
              'name': 'altLa',
              'matchEndReg': 0,
              'captures': [
                {'group': 1, 'name': null, 'startReg': 1, 'endReg': 2},
              ],
            },
          ],
          'startStates': _allStartStates(0),
          'tagCommands': [
            <Object?>[],
            [
              {'op': 'setPos', 'dst': 0}, // pos=1
              {'op': 'setPos', 'dst': 1}, // pos=1
            ],
            [
              {'op': 'setPos', 'dst': 2},
            ],
            [
              // `|b` branch does not capture group 1: clear (r1, r2) on candRegs only.
              {'op': 'setNeg', 'dst': 1},
              {'op': 'setNeg', 'dst': 2},
            ],
          ],
          'states': [
            _state(id: 0, transitions: [_trans(classId: 2, to: 1)]),
            _state(id: 1, transitions: [_trans(classId: 3, to: 2, tagCmd: 1)]),
            _state(
              id: 2,
              acceptRule: 0,
              finalTagCmd: 3,
              eofAcceptRule: 0,
              eofTagCmd: 0,
              saveMarker: true,
              transitions: [
                _trans(classId: 3, to: 3), // more 'b' (fallthru if no 'c')
                _trans(classId: 4, to: 4), // 'c'
              ],
            ),
            _state(
              id: 3,
              transitions: [
                _trans(classId: 3, to: 3),
                _trans(classId: 4, to: 4),
              ],
            ),
            _state(
              id: 4,
              acceptRule: 0,
              finalTagCmd: 2,
              eofAcceptRule: 0,
              eofTagCmd: 2,
            ),
          ],
        };
        expectValidScannerIrJson(jsonEncode(irAlt));
        for (final (input, expectedCaptures) in const [
          ('ab', <(int, int)?>[null]),
          ('abb', <(int, int)?>[null]),
          ('abc', <(int, int)?>[(1, 3)]),
          ('abbc', <(int, int)?>[(1, 4)]),
        ]) {
          final res = interpretJsonIr(irAlt, input, 0);
          expect(
            res,
            equals(
              E2eIrMatch(
                ruleId: 0,
                start: 0,
                end: 1,
                captures: expectedCaptures,
              ),
            ),
            reason: 'a(?=(b+c)|b) on "$input"',
          );
          expectMatchesRegExpOracle(r'a(?=(b+c)|b)', input, 0, res);
        }

        // 2. Models single-rule `a(?=(b+(?:cd)?))` on "abbcd" -> captures [(1, 5)] ("bbcd").
        final irOpt = <String, Object?>{
          'format': 're2dart-ir',
          'version': 1,
          'unicode': true,
          'matchPolicy': 'longestMatch',
          'alphabet': _alphabetForChars([
            0x61,
            0x62,
            0x63,
            0x64,
          ]), // a=2,b=3,c=4,d=5
          'registerCount': 3,
          'needsMarker': true,
          'rules': [
            {
              'id': 0,
              'name': 'optTail',
              'matchEndReg': 0,
              'captures': [
                {'group': 1, 'name': null, 'startReg': 1, 'endReg': 2},
              ],
            },
          ],
          'startStates': _allStartStates(0),
          'tagCommands': [
            <Object?>[],
            [
              {'op': 'setPos', 'dst': 0},
              {'op': 'setPos', 'dst': 1},
            ],
            [
              {'op': 'setPos', 'dst': 2},
            ],
          ],
          'states': [
            _state(id: 0, transitions: [_trans(classId: 2, to: 1)]),
            _state(id: 1, transitions: [_trans(classId: 3, to: 2, tagCmd: 1)]),
            _state(
              id: 2,
              acceptRule: 0,
              finalTagCmd: 2,
              eofAcceptRule: 0,
              eofTagCmd: 0,
              saveMarker: true,
              transitions: [
                _trans(classId: 3, to: 2),
                _trans(classId: 4, to: 3),
              ],
            ),
            _state(id: 3, transitions: [_trans(classId: 5, to: 4)]),
            _state(
              id: 4,
              acceptRule: 0,
              finalTagCmd: 2,
              eofAcceptRule: 0,
              eofTagCmd: 2,
            ),
          ],
        };
        expectValidScannerIrJson(jsonEncode(irOpt));
        final abbcd = interpretJsonIr(irOpt, 'abbcd', 0);
        expect(
          abbcd,
          equals(
            const E2eIrMatch(ruleId: 0, start: 0, end: 1, captures: [(1, 5)]),
          ),
        );
        expectMatchesRegExpOracle(r'a(?=(b+(?:cd)?))', 'abbcd', 0, abbcd);
      },
    );

    test(
      'single-rule longestMatch with variable-length r1(?=r2) keeps longer effective match and is invariant under adding unrelated rules',
      () {
        // 1. Models `a(?:b)?(?=c|bcde)` on "abcde" -> [0..2] ("ab"), NOT [0..1].
        Map<String, Object?> makeVarR1Ir({required bool includeDeadRuleZ}) {
          final rules = <Object?>[
            {
              'id': 0,
              'name': 'varR1',
              'matchEndReg': 0,
              'captures': <Object?>[],
            },
            if (includeDeadRuleZ)
              {
                'id': 1,
                'name': 'deadZ',
                'matchEndReg': null,
                'captures': <Object?>[],
              },
          ];
          final chars = <int>[
            0x61, // a=2
            0x62, // b=3
            0x63, // c=4
            0x64, // d=5
            0x65, // e=6
            if (includeDeadRuleZ) 0x7A, // z=7
          ];
          final states = <Object?>[
            _state(
              id: 0,
              transitions: [
                _trans(classId: 2, to: 1),
                if (includeDeadRuleZ) _trans(classId: 7, to: 10),
              ],
            ),
            _state(
              id: 1,
              transitions: [
                _trans(classId: 3, to: 2, tagCmd: 2), // 'b': save r1=1
                _trans(classId: 4, to: 6, tagCmd: 1), // 'c': save r0=1
              ],
            ),
            _state(
              id: 2,
              transitions: [
                _trans(classId: 3, to: 7, tagCmd: 1), // 'b': save r0=2
                _trans(classId: 4, to: 3, tagCmd: 1), // 'c': save r0=2
              ],
            ),
            _state(
              id: 3,
              acceptRule: 0,
              finalTagCmd: 0,
              eofAcceptRule: 0,
              eofTagCmd: 0,
              saveMarker: true,
              transitions: [_trans(classId: 5, to: 4)], // 'd' -> fallthru
            ),
            _state(id: 4, transitions: [_trans(classId: 6, to: 5)]), // 'e'
            _state(
              id: 5,
              acceptRule: 0,
              finalTagCmd: 3, // copy r0 <- r1 (= 1)
              eofAcceptRule: 0,
              eofTagCmd: 3,
            ),
            _state(id: 6, acceptRule: 0, eofAcceptRule: 0),
            _state(id: 7, transitions: [_trans(classId: 4, to: 8)]),
            _state(id: 8, transitions: [_trans(classId: 5, to: 9)]),
            _state(id: 9, transitions: [_trans(classId: 6, to: 6)]),
            if (includeDeadRuleZ)
              _state(id: 10, acceptRule: 1, eofAcceptRule: 1),
          ];
          return <String, Object?>{
            'format': 're2dart-ir',
            'version': 1,
            'unicode': true,
            'matchPolicy': 'longestMatch',
            'alphabet': _alphabetForChars(chars),
            'registerCount': 2,
            'needsMarker': true,
            'rules': rules,
            'startStates': _allStartStates(0),
            'tagCommands': [
              <Object?>[],
              [
                {'op': 'setPos', 'dst': 0},
              ],
              [
                {'op': 'setPos', 'dst': 1},
              ],
              [
                {'op': 'copy', 'dst': 0, 'src': 1},
              ],
            ],
            'states': states,
          };
        }

        final irSingle = makeVarR1Ir(includeDeadRuleZ: false);
        final irWithZ = makeVarR1Ir(includeDeadRuleZ: true);
        expectValidScannerIrJson(jsonEncode(irSingle));
        expectValidScannerIrJson(jsonEncode(irWithZ));

        for (final (input, expectedEnd) in const [
          ('abcde', 2),
          ('abcd', 2),
          ('abbcde', 2),
          ('ac', 1),
        ]) {
          final m1 = interpretJsonIr(irSingle, input, 0);
          final m2 = interpretJsonIr(irWithZ, input, 0);
          expect(m1, equals(E2eIrMatch(ruleId: 0, start: 0, end: expectedEnd)));
          expect(m2, equals(m1));
          expectMatchesRegExpOracle(r'a(?:b)?(?=c|bcde)', input, 0, m1);
        }

        // 2. Models single-rule `a(?:b)?(?=\B|bcde)` (lookaheadAcceptRule + matchEndReg)
        // on "abcde" -> [0..2] ("ab").
        final irLa = <String, Object?>{
          'format': 're2dart-ir',
          'version': 1,
          'unicode': true,
          'matchPolicy': 'longestMatch',
          'alphabet': _alphabetForChars([
            0x61,
            0x62,
            0x63,
            0x64,
            0x65,
          ]), // a=2,b=3,c=4,d=5,e=6
          'registerCount': 2,
          'needsMarker': true,
          'rules': [
            {
              'id': 0,
              'name': 'varR1La',
              'matchEndReg': 0,
              'captures': <Object?>[],
            },
          ],
          'startStates': _allStartStates(0),
          'tagCommands': [
            <Object?>[],
            [
              {'op': 'setPos', 'dst': 0},
            ],
            [
              {'op': 'setPos', 'dst': 1},
            ],
            [
              {'op': 'copy', 'dst': 0, 'src': 1},
            ],
          ],
          'states': [
            _state(id: 0, transitions: [_trans(classId: 2, to: 1)]),
            _state(
              id: 1,
              transitions: [
                _trans(
                  classId: 3,
                  to: 2,
                  tagCmd: 2, // r1 = 1
                  lookaheadAcceptRule: 0,
                  lookaheadTagCmd: 1, // cand r0 = 1
                ),
              ],
            ),
            _state(
              id: 2,
              transitions: [
                _trans(
                  classId: 4,
                  to: 3,
                  lookaheadAcceptRule: 0,
                  lookaheadTagCmd: 1, // cand r0 = 2 > 1
                ),
              ],
            ),
            _state(id: 3, transitions: [_trans(classId: 5, to: 4)]),
            _state(id: 4, transitions: [_trans(classId: 6, to: 5)]),
            _state(
              id: 5,
              acceptRule: 0,
              finalTagCmd: 3, // cand r0 = r1 (= 1) < 2 -> must NOT overwrite!
              eofAcceptRule: 0,
              eofTagCmd: 3,
            ),
          ],
        };
        expectValidScannerIrJson(jsonEncode(irLa));
        final laRes = interpretJsonIr(irLa, 'abcde', 0);
        expect(laRes, equals(const E2eIrMatch(ruleId: 0, start: 0, end: 2)));
        expectMatchesRegExpOracle(r'a(?:b)?(?=\B|bcde)', 'abcde', 0, laRes);

        // 3. Models `a+(?=b|a+bc)` on "aaabc" -> [0..3] ("aaa"), invariant
        // with/without dummy Rule 1 "z".
        Map<String, Object?> makeKleeneR1Ir({required bool includeDeadRuleZ}) {
          final chars = <int>[
            0x61, // a=2
            0x62, // b=3
            0x63, // c=4
            if (includeDeadRuleZ) 0x7A, // z=5
          ];
          return <String, Object?>{
            'format': 're2dart-ir',
            'version': 1,
            'unicode': true,
            'matchPolicy': 'longestMatch',
            'alphabet': _alphabetForChars(chars),
            'registerCount': 2,
            'needsMarker': true,
            'rules': [
              {
                'id': 0,
                'name': 'kleeneR1',
                'matchEndReg': 0,
                'captures': <Object?>[],
              },
              if (includeDeadRuleZ)
                {
                  'id': 1,
                  'name': 'deadZ',
                  'matchEndReg': null,
                  'captures': <Object?>[],
                },
            ],
            'startStates': _allStartStates(0),
            'tagCommands': [
              <Object?>[],
              [
                {'op': 'setPos', 'dst': 1},
              ],
              [
                {'op': 'setPos', 'dst': 0},
              ],
              [
                {'op': 'copy', 'dst': 0, 'src': 1},
              ],
            ],
            'states': [
              _state(
                id: 0,
                transitions: [
                  _trans(classId: 2, to: 1),
                  if (includeDeadRuleZ) _trans(classId: 5, to: 6),
                ],
              ),
              _state(
                id: 1,
                transitions: [
                  _trans(classId: 2, to: 2, tagCmd: 1), // r1=1
                  _trans(classId: 3, to: 4, tagCmd: 2), // r0=1
                ],
              ),
              _state(
                id: 2,
                transitions: [
                  _trans(classId: 2, to: 2, tagCmd: 1), // r1=pos
                  _trans(classId: 3, to: 3, tagCmd: 2), // r0=pos (= 3)
                ],
              ),
              _state(
                id: 3,
                acceptRule: 0,
                finalTagCmd: 0,
                eofAcceptRule: 0,
                eofTagCmd: 0,
                saveMarker: true,
                transitions: [_trans(classId: 4, to: 5)], // 'c'
              ),
              _state(id: 4, acceptRule: 0, eofAcceptRule: 0),
              _state(
                id: 5,
                acceptRule: 0,
                finalTagCmd: 3, // cand r0 = r1 (= 2) < 3 -> must NOT overwrite!
                eofAcceptRule: 0,
                eofTagCmd: 3,
              ),
              if (includeDeadRuleZ)
                _state(id: 6, acceptRule: 1, eofAcceptRule: 1),
            ],
          };
        }

        final irK1 = makeKleeneR1Ir(includeDeadRuleZ: false);
        final irK2 = makeKleeneR1Ir(includeDeadRuleZ: true);
        expectValidScannerIrJson(jsonEncode(irK1));
        expectValidScannerIrJson(jsonEncode(irK2));

        final aaabc1 = interpretJsonIr(irK1, 'aaabc', 0);
        final aaabc2 = interpretJsonIr(irK2, 'aaabc', 0);
        expect(aaabc1, equals(const E2eIrMatch(ruleId: 0, start: 0, end: 3)));
        expect(aaabc2, equals(aaabc1));
        expectMatchesRegExpOracle(r'a+(?=b|a+bc)', 'aaabc', 0, aaabc1);
      },
    );

    test(
      'recordCandidate isolates candRegs from live regs in both !useEffectiveEnd and useEffectiveEnd modes',
      () {
        // State 0 --'a'(setPos r0=0)--> State 1
        // State 1 --'b'(lookaheadAcceptRule=0, lookaheadTagCmd=[setNeg r0, setPos r1],
        //               consuming tagCmd=[copy r1=r0, setPos r2=1], to=2)--> State 2 (acceptRule=0)
        // If lookaheadTagCmd mutated live regs in place, consuming tagCmd would
        // copy r0=-1 into r1 instead of r0=0, corrupting state 2's capture!
        Map<String, Object?> makeIsolationIr({
          required String matchPolicy,
        }) => <String, Object?>{
          'format': 're2dart-ir',
          'version': 1,
          'unicode': true,
          'matchPolicy': matchPolicy,
          'alphabet': _alphabetForChars([0x61, 0x62]), // a=2, b=3
          'registerCount': 3,
          'needsMarker': false,
          'rules': [
            {
              'id': 0,
              'name': 'r0',
              'matchEndReg': null,
              'captures': [
                {'group': 1, 'name': null, 'startReg': 1, 'endReg': 2},
              ],
            },
          ],
          'startStates': _allStartStates(0),
          'tagCommands': [
            <Object?>[],
            [
              {'op': 'setPos', 'dst': 0}, // pos=0 -> r0=0
            ],
            [
              // Speculative lookaheadTagCmd clobbers r0=-1 in candRegs only!
              {'op': 'setNeg', 'dst': 0},
              {'op': 'setPos', 'dst': 1},
            ],
            [
              // Consuming tagCmd reads live r0 (MUST still be 0!) into r1.
              {'op': 'copy', 'dst': 1, 'src': 0},
            ],
            [
              {'op': 'setPos', 'dst': 2}, // pos=2 -> r2=2
            ],
          ],
          'states': [
            _state(
              id: 0,
              transitions: [_trans(classId: 2, to: 1, tagCmd: 1)],
            ),
            _state(
              id: 1,
              transitions: [
                _trans(
                  classId: 3,
                  to: 2,
                  tagCmd: 3,
                  lookaheadAcceptRule: 0,
                  lookaheadTagCmd: 2,
                ),
              ],
            ),
            _state(
              id: 2,
              acceptRule: 0,
              finalTagCmd: 4,
              eofAcceptRule: 0,
              eofTagCmd: 4,
            ),
          ],
        };

        for (final policy in const ['leftmostFirst', 'longestMatch']) {
          final ir = makeIsolationIr(matchPolicy: policy);
          expectValidScannerIrJson(jsonEncode(ir));
          expect(
            interpretJsonIr(ir, 'ab', 0),
            equals(
              const E2eIrMatch(ruleId: 0, start: 0, end: 2, captures: [(0, 2)]),
            ),
            reason: 'Failed isolation under matchPolicy=$policy',
          );
        }
      },
    );

    test(
      'direct interpretJsonIr validates format, version, non-empty states, and sequential rule/state IDs',
      () {
        final badFormat = _canonicalTwoRuleIr()..['format'] = 'wrong-ir';
        expect(() => interpretJsonIr(badFormat, '1', 0), throwsFormatException);

        final badVersion = _canonicalTwoRuleIr()..['version'] = 2;
        expect(
          () => interpretJsonIr(badVersion, '1', 0),
          throwsFormatException,
        );

        final badRuleId = _canonicalTwoRuleIr();
        ((badRuleId['rules'] as List<Object?>)[1]
                as Map<String, Object?>)['id'] =
            9;
        expect(() => interpretJsonIr(badRuleId, '1', 0), throwsFormatException);

        final badStateId = _canonicalTwoRuleIr();
        ((badStateId['states'] as List<Object?>)[1]
                as Map<String, Object?>)['id'] =
            7;
        expect(
          () => interpretJsonIr(badStateId, '1', 0),
          throwsFormatException,
        );

        final emptyStates = _canonicalTwoRuleIr()..['states'] = <Object?>[];
        expect(
          () => interpretJsonIr(emptyStates, '1', 0),
          throwsFormatException,
        );
      },
    );
  });

  // -------------------------------------------------------------------------
  // Group 4: expectValidDotGraph
  // -------------------------------------------------------------------------
  group('4. expectValidDotGraph', () {
    test(
      'accepts rich valid digraph with comments, escapes, HTML labels, subgraphs, strict, and quoted name',
      () {
        const dot = r'''
// Top-level line comment
# Preprocessor comment
/* Multi-line
   block comment */
strict digraph "my-scanner" {
  rankdir=LR;
  node [shape=circle];
  __start [shape=point];
  subgraph cluster_0 {
    s0 [label=<s<sub>0</sub>>, style="dashed"];
    s1 [shape=doublecircle, label="Accept: \"num\" \\ \n" + "more"];
  }
  __start -> s0:w;
  s0 -> s1 [label="[0-9] / r0=p\\"];
}
''';
        expectValidDotGraph(dot, expectedGraphName: 'my-scanner');
        expectValidDotGraph(
          'digraph re2dart { s0 -> s1; }',
          expectedGraphName: 're2dart',
        );
      },
    );

    test('rejects empty or comment-only DOT input', () {
      expect(() => expectValidDotGraph(''), throwsA(isA<TestFailure>()));
      expect(
        () => expectValidDotGraph('// only a comment\n/* block */'),
        throwsA(isA<TestFailure>()),
      );
    });

    test('rejects undirected graph header or missing digraph', () {
      expect(
        () => expectValidDotGraph('graph g { a -> b; }'),
        throwsA(isA<TestFailure>()),
      );
      expect(
        () => expectValidDotGraph('{ a -> b; }'),
        throwsA(isA<TestFailure>()),
      );
    });

    test('rejects wrong or missing expectedGraphName', () {
      expect(
        () => expectValidDotGraph(
          'digraph actual { s0 -> s1; }',
          expectedGraphName: 'expected',
        ),
        throwsA(isA<TestFailure>()),
      );
      expect(
        () => expectValidDotGraph(
          'digraph { s0 -> s1; }',
          expectedGraphName: 'expected',
        ),
        throwsA(isA<TestFailure>()),
      );
    });

    test('rejects empty graph body and attribute-only graph', () {
      expect(
        () => expectValidDotGraph('digraph g {}'),
        throwsA(isA<TestFailure>()),
      );
      expect(
        () =>
            expectValidDotGraph('digraph g { rankdir=LR; node [shape=box]; }'),
        throwsA(isA<TestFailure>()),
      );
    });

    test('rejects undirected edge operator --', () {
      expect(
        () => expectValidDotGraph('digraph g { s0 -- s1; }'),
        throwsA(isA<TestFailure>()),
      );
    });

    test('rejects unbalanced braces and brackets', () {
      expect(
        () => expectValidDotGraph('digraph g { s0 -> s1;'),
        throwsA(isA<TestFailure>()),
      );
      expect(
        () => expectValidDotGraph('digraph g { s0 [label="ok"; }'),
        throwsA(isA<TestFailure>()),
      );
    });

    test(
      'rejects unterminated string, dangling escaped quote, and unescaped interior quote',
      () {
        expect(
          () => expectValidDotGraph('digraph g { s0 [label="unterminated]; }'),
          throwsA(isA<TestFailure>()),
        );
        expect(
          () => expectValidDotGraph(r'digraph g { s0 [label="dangling\"]; }'),
          throwsA(isA<TestFailure>()),
        );
        expect(
          () => expectValidDotGraph('digraph g { s0 [label="a"b"]; }'),
          throwsA(isA<TestFailure>()),
        );
        expect(
          () => expectValidDotGraph('digraph g { s0 [label="a"b"c"]; }'),
          throwsA(isA<TestFailure>()),
        );
        expect(
          () => expectValidDotGraph('digraph g { s0 [label="line1\nline2"]; }'),
          throwsA(isA<TestFailure>()),
        );
      },
    );

    test(
      'rejects unterminated block comment, unterminated HTML label, and trailing garbage',
      () {
        expect(
          () => expectValidDotGraph('digraph g { s0 -> s1; /* unclosed'),
          throwsA(isA<TestFailure>()),
        );
        expect(
          () => expectValidDotGraph('digraph g { s0 [label=<unclosed]; }'),
          throwsA(isA<TestFailure>()),
        );
        expect(
          () => expectValidDotGraph('digraph g { s0 -> s1; } trailing'),
          throwsA(isA<TestFailure>()),
        );
      },
    );

    test('rejects malformed attribute pairs', () {
      expect(
        () => expectValidDotGraph('digraph g { s0 [label]; }'),
        throwsA(isA<TestFailure>()),
      );
      expect(
        () => expectValidDotGraph('digraph g { s0 [label=]; }'),
        throwsA(isA<TestFailure>()),
      );
    });

    test(
      'rejects unquoted Graphviz reserved keywords (case-insensitively) while accepting quoted forms',
      () {
        for (final bad in const [
          'digraph g { node; }',
          'digraph g { digraph -> strict; }',
          'digraph g { edge -> graph; }',
          'digraph node { s0 -> s1; }',
          'digraph NODE { s0 -> s1; }',
          'digraph g { s0 [node=edge]; }',
          'digraph g { s0:node -> s1; }',
          'digraph g { subgraph edge { s0; } }',
        ]) {
          expect(
            () => expectValidDotGraph(bad),
            throwsA(isA<TestFailure>()),
            reason: 'Should reject reserved keyword DOT: $bad',
          );
        }
        expectValidDotGraph(
          'digraph "node" { "node" -> "edge" ["graph"="strict"]; }',
          expectedGraphName: 'node',
        );
      },
    );

    test(
      'rejects raw/escaped NUL across strings/HTML/comments, lone UTF-16 surrogates, and post-block-comment # while accepting + LHS and line continuations',
      () {
        for (final badNul in const [
          'digraph g { s0 [label="a\\\x00b"]; }',
          'digraph G { s0 [label=<\x00>]; }',
          'digraph G { /* a\x00b */ s0 -> s1; }',
          'digraph G {\n  a -> b;\n  // x\x00y\n  c -> d;\n}\n',
          '# hdr\x00drop\ndigraph G { s0 -> s1; }\n',
        ]) {
          expect(
            () => expectValidDotGraph(badNul),
            throwsA(
              isA<TestFailure>().having(
                (e) => e.message,
                'message',
                contains('NUL'),
              ),
            ),
            reason: 'Should reject DOT containing NUL: $badNul',
          );
        }

        for (final bad in const [
          'digraph g { s0 [label="\uD800"]; }',
          'digraph g { s0 [label="\uDC00"]; }',
          'digraph g { s0\uDC00 -> s1; }',
          'digraph g { s0 [label=<\uD800>]; }',
          'digraph g {\n/* multi\nline */ # not at line start\n s0 -> s1;\n}',
        ]) {
          expect(
            () => expectValidDotGraph(bad),
            throwsA(isA<TestFailure>()),
            reason: 'Should reject invalid DOT: $bad',
          );
        }

        // Valid graph-level concatenated LHS, CRLF/LF continuations, and astral emoji.
        expectValidDotGraph('digraph g { "rank" + "dir" = "LR"; s0 -> s1; }');
        expectValidDotGraph('digraph g { s0 [label="line1\\\r\nline2"]; }');
        expectValidDotGraph('digraph g { s0 [label="line1\\\nline2"]; }');
        expectValidDotGraph('digraph g { s0 [label="emoji 😀"]; }');
      },
    );
  });

  // -------------------------------------------------------------------------
  // Group 5: expectValidMermaidDiagram
  // -------------------------------------------------------------------------
  group('5. expectValidMermaidDiagram', () {
    test(
      'accepts comprehensive stateDiagram-v2 with quotes, notes, composites, and astral emoji',
      () {
        const diagram =
            '%% Leading comment\r\n'
            '\r\n'
            'stateDiagram-v2\r\n'
            '  direction LR\r\n'
            '  classDef accept fill:#dfd\r\n'
            '  state "Start \\"0\\"" as s0\r\n'
            '  [*] --> s0\r\n'
            '  s0 --> s1 : "[0-9:;()<>\\\\\\"😀] / t0=p"\r\n'
            '  s1 : s1 (Accept: number)\r\n'
            '  class s1 accept\r\n'
            '  note right of s1 : single-line note\r\n'
            '  note left of s0\r\n'
            '    multiline note body\r\n'
            '  end note\r\n'
            '  state Group {\r\n'
            '    [*] --> inner\r\n'
            '    inner --> [*]\r\n'
            '  }\r\n';
        expectValidMermaidDiagram(diagram);
      },
    );

    test(
      'accepts Mermaid label ending in escaped backslash and rejects dangling triple backslash or empty label or tab in note',
      () {
        expectValidMermaidDiagram(
          'stateDiagram-v2\n  [*] --> s0\n  s0 --> s1 : "foo\\\\"',
        );
        expect(
          () => expectValidMermaidDiagram(
            'stateDiagram-v2\n  [*] --> s0\n  s0 --> s1 : "foo\\\\\\"',
          ),
          throwsA(isA<TestFailure>()),
        );
        expect(
          () => expectValidMermaidDiagram(
            'stateDiagram-v2\n  [*] --> s0\n  s0 --> s1 :',
          ),
          throwsA(isA<TestFailure>()),
        );
        expect(
          () => expectValidMermaidDiagram(
            'stateDiagram-v2\n  [*] --> s0\n  note right of s0 : bad\tnote',
          ),
          throwsA(isA<TestFailure>()),
        );
      },
    );

    test('rejects empty or comment-only diagram', () {
      expect(() => expectValidMermaidDiagram(''), throwsA(isA<TestFailure>()));
      expect(
        () => expectValidMermaidDiagram('%% comment only\n   \n'),
        throwsA(isA<TestFailure>()),
      );
    });

    test('rejects wrong header (v1 stateDiagram, flowchart, digraph)', () {
      expect(
        () => expectValidMermaidDiagram('stateDiagram\n  [*] --> s0'),
        throwsA(isA<TestFailure>()),
      );
      expect(
        () => expectValidMermaidDiagram('flowchart LR\n  A --> B'),
        throwsA(isA<TestFailure>()),
      );
    });

    test(
      'rejects missing [*] --> entry arrow and self-pseudo-state [*] --> [*]',
      () {
        expect(
          () => expectValidMermaidDiagram('stateDiagram-v2\n  s0 --> s1'),
          throwsA(isA<TestFailure>()),
        );
        expect(
          () => expectValidMermaidDiagram('stateDiagram-v2\n  [*] --> [*]'),
          throwsA(isA<TestFailure>()),
        );
      },
    );

    test('rejects invalid arrows and missing endpoints', () {
      for (final bad in [
        'stateDiagram-v2\n  [*] --> s0\n  s0 -> s1',
        'stateDiagram-v2\n  [*] --> s0\n  s0 ---> s1',
        'stateDiagram-v2\n  [*] --> s0\n  s0 ==> s1',
        'stateDiagram-v2\n  [*] --> s0\n  --> s1',
        'stateDiagram-v2\n  [*] --> s0\n  s0 -->',
      ]) {
        expect(
          () => expectValidMermaidDiagram(bad),
          throwsA(isA<TestFailure>()),
          reason: 'Should reject: $bad',
        );
      }
    });

    test(
      'rejects unterminated quote, dangling backslash, unescaped interior quote, and split newline label',
      () {
        for (final bad in [
          'stateDiagram-v2\n  [*] --> s0\n  s0 --> s1 : "unclosed',
          'stateDiagram-v2\n  [*] --> s0\n  s0 --> s1 : "dangling\\"',
          'stateDiagram-v2\n  [*] --> s0\n  s0 --> s1 : "a"b"',
          'stateDiagram-v2\n  [*] --> s0\n  s0 --> s1 : "line1\nline2"',
          'stateDiagram-v2\n  [*] --> s0\n  state "bad"quote" as s1',
        ]) {
          expect(
            () => expectValidMermaidDiagram(bad),
            throwsA(isA<TestFailure>()),
            reason: 'Should reject: $bad',
          );
        }
      },
    );

    test(
      'rejects unquoted Mermaid-breaking punctuation or quotes in transition label',
      () {
        expect(
          () => expectValidMermaidDiagram(
            'stateDiagram-v2\n  [*] --> s0\n  s0 --> s1 : a:b',
          ),
          throwsA(isA<TestFailure>()),
        );
        expect(
          () => expectValidMermaidDiagram(
            'stateDiagram-v2\n  [*] --> s0\n  s0 --> s1 : [0-9]',
          ),
          throwsA(isA<TestFailure>()),
        );
        expect(
          () => expectValidMermaidDiagram(
            'stateDiagram-v2\n  [*] --> s0\n  s0 --> s1 : foo"bar',
          ),
          throwsA(isA<TestFailure>()),
        );
      },
    );

    test('rejects raw ASCII control characters and lone UTF-16 surrogates', () {
      expect(
        () => expectValidMermaidDiagram(
          'stateDiagram-v2\n  [*] --> s0\n  s0 --> s1 : "a\x00b"',
        ),
        throwsA(isA<TestFailure>()),
      );
      expect(
        () => expectValidMermaidDiagram(
          'stateDiagram-v2\n  [*] --> s0\n  s0 --> s1 : "a\tb"',
        ),
        throwsA(isA<TestFailure>()),
      );
      expect(
        () => expectValidMermaidDiagram(
          'stateDiagram-v2\n  [*] --> s0\n  s0 --> s1 : "\uD800"',
        ),
        throwsA(isA<TestFailure>()),
      );
      expect(
        () => expectValidMermaidDiagram(
          'stateDiagram-v2\n  [*] --> s0\n  s0 --> s1 : "\uDC00"',
        ),
        throwsA(isA<TestFailure>()),
      );
    });

    test('rejects unclosed note, unbalanced braces, and garbage lines', () {
      expect(
        () => expectValidMermaidDiagram(
          'stateDiagram-v2\n  [*] --> s0\n  note right of s0\n    text',
        ),
        throwsA(isA<TestFailure>()),
      );
      expect(
        () => expectValidMermaidDiagram(
          'stateDiagram-v2\n  [*] --> s0\n  state C {\n    [*] --> s1',
        ),
        throwsA(isA<TestFailure>()),
      );
      expect(
        () => expectValidMermaidDiagram('stateDiagram-v2\n  [*] --> s0\n  }'),
        throwsA(isA<TestFailure>()),
      );
      expect(
        () => expectValidMermaidDiagram(
          'stateDiagram-v2\n  [*] --> s0\n  not valid mermaid syntax',
        ),
        throwsA(isA<TestFailure>()),
      );
    });

    test(
      'accepts class comma-spaces, trailing semicolons, numeric style IDs, ::: shorthand, and stereo pseudo-states',
      () {
        const diagram = '''
stateDiagram-v2
  direction LR;
  classDef acc fill:#dfd
  [*] --> 0
  0 --> s1:::acc : "a{b}c foo(bar)"
  s1:::acc : Accept (rule 0: ok)
  s1:::acc
  class 0, s1 acc;
  style 0 fill:#dfd
  state choiceNode <<choice>>
  s1 --> choiceNode
''';
        expectValidMermaidDiagram(diagram);
      },
    );

    test(
      'rejects unbalanced state description quote, reserved keywords, ::: on [*], stereo brace, unquoted {}, raw tabs in notes/classDef, and composite-only entry',
      () {
        for (final bad in const [
          'stateDiagram-v2\n  [*] --> s0\n  s0 : Accept "unclosed\n',
          'stateDiagram-v2\n  [*] --> s0\n  direction : bogus\n',
          'stateDiagram-v2\n  [*] --> s0\n  state : bogus\n',
          'stateDiagram-v2\n  [*] --> s0\n  note : bogus\n',
          'stateDiagram-v2\n  [*] --> s0\n  end : bogus\n',
          'stateDiagram-v2\n  [*] --> s0\n  classDef : bogus\n',
          'stateDiagram-v2\n  [*] --> s0\n  class : bogus\n',
          'stateDiagram-v2\n  [*] --> s0\n  style : bogus\n',
          'stateDiagram-v2\n  [*] --> direction\n',
          'stateDiagram-v2\n  [*] --> s0\n  style state fill:#dfd\n',
          'stateDiagram-v2\n  [*] --> s0\n  class note acc\n',
          'stateDiagram-v2\n  [*]:::acc --> s0\n',
          'stateDiagram-v2\n  [*] --> s0\n  s0 --> s1::acc\n',
          'stateDiagram-v2\n  [*] --> c\n  state c <<choice>> {\n    [*] --> s0\n  }\n',
          'stateDiagram-v2\n  [*] --> s0\n  s0 --> s1 : a{b}c\n',
          'stateDiagram-v2\n  [*] --> s0\n  note left of s0\n    bad\tnote\n  end note\n',
          'stateDiagram-v2\n  [*] --> s0\n  classDef acc\tfill:#dfd\n',
          'stateDiagram-v2\n  [*] --> s0\n  style s0\tfill:#dfd\n',
          'stateDiagram-v2\n  state C {\n    [*] --> s0\n  }\n',
        ]) {
          expect(
            () => expectValidMermaidDiagram(bad),
            throwsA(isA<TestFailure>()),
            reason: 'Should reject invalid Mermaid: $bad',
          );
        }
      },
    );

    test(
      'accepts Mermaid v11 entity-escaped unquoted transition labels and literal parentheses',
      () {
        for (final valid in const [
          'stateDiagram-v2\n  [*] --> s0\n  s0 --> s1 : foo(bar)\n',
          'stateDiagram-v2\n  [*] --> s0\n  s0 --> s1 : #91;#92;t-#92;r ()#93; / LA #35;0#58; ctx (r1=pos, r2=-1)\n',
          'stateDiagram-v2\n  [*] --> s0\n  s0 --> s1 : #91;#92;x00#34;()#58;-#60;#62;#92;#91;#93;#123;#125;#37;#37;#93;\n',
          'stateDiagram-v2\n  [*] --> s0\n  s0 --> s1 : #quot;#amp;#lt;#gt;#nbsp;#a1B2;\n',
          'stateDiagram-v2\n  [*] --> s0\n  s0 --> s1 : #1; #55295; #57344; #1114111; 100% a%b\n',
        ]) {
          expectValidMermaidDiagram(valid);
        }
      },
    );

    test(
      'rejects bare semicolons, invalid or out-of-range Mermaid entities, unescaped %%, and breaking punctuation in unquoted transition labels',
      () {
        for (final bad in const [
          'stateDiagram-v2\n  [*] --> s0\n  s0 --> s1 : a;b\n',
          'stateDiagram-v2\n  [*] --> s0\n  s0 --> s1 : #91;a#93;;\n',
          'stateDiagram-v2\n  [*] --> s0\n  s0 --> s1 : ;#91;a#93;\n',
          'stateDiagram-v2\n  [*] --> s0\n  s0 --> s1 : #\n',
          'stateDiagram-v2\n  [*] --> s0\n  s0 --> s1 : #;\n',
          'stateDiagram-v2\n  [*] --> s0\n  s0 --> s1 : #91\n',
          'stateDiagram-v2\n  [*] --> s0\n  s0 --> s1 : #0;\n',
          'stateDiagram-v2\n  [*] --> s0\n  s0 --> s1 : #000;\n',
          'stateDiagram-v2\n  [*] --> s0\n  s0 --> s1 : #55296;\n',
          'stateDiagram-v2\n  [*] --> s0\n  s0 --> s1 : #56320;\n',
          'stateDiagram-v2\n  [*] --> s0\n  s0 --> s1 : #57343;\n',
          'stateDiagram-v2\n  [*] --> s0\n  s0 --> s1 : #1114112;\n',
          'stateDiagram-v2\n  [*] --> s0\n  s0 --> s1 : #999999999999999999999999;\n',
          'stateDiagram-v2\n  [*] --> s0\n  s0 --> s1 : #foo\n',
          'stateDiagram-v2\n  [*] --> s0\n  s0 --> s1 : #91a;\n',
          'stateDiagram-v2\n  [*] --> s0\n  s0 --> s1 : #_foo;\n',
          'stateDiagram-v2\n  [*] --> s0\n  s0 --> s1 : a%%b\n',
          'stateDiagram-v2\n  [*] --> s0\n  s0 --> s1 : %%comment\n',
          'stateDiagram-v2\n  [*] --> s0\n  s0 --> s1 : trail%%\n',
          'stateDiagram-v2\n  [*] --> s0\n  s0 --> s1 : a:b\n',
          'stateDiagram-v2\n  [*] --> s0\n  s0 --> s1 : a[b\n',
          'stateDiagram-v2\n  [*] --> s0\n  s0 --> s1 : a]b\n',
          'stateDiagram-v2\n  [*] --> s0\n  s0 --> s1 : a<b\n',
          'stateDiagram-v2\n  [*] --> s0\n  s0 --> s1 : a>b\n',
          'stateDiagram-v2\n  [*] --> s0\n  s0 --> s1 : a{b\n',
          'stateDiagram-v2\n  [*] --> s0\n  s0 --> s1 : a}b\n',
          'stateDiagram-v2\n  [*] --> s0\n  s0 --> s1 : a"b\n',
        ]) {
          expect(
            () => expectValidMermaidDiagram(bad),
            throwsA(isA<TestFailure>()),
            reason:
                'Should reject invalid unquoted Mermaid transition label: $bad',
          );
        }
      },
    );
  });

  // -------------------------------------------------------------------------
  // Group 6: expectSurrogateSafe15BitDartTables
  // -------------------------------------------------------------------------
  group('6. expectSurrogateSafe15BitDartTables', () {
    test(
      'accepts realistic standalone ScannerTable.equivalenceStride output with 15-bit escapes and comments',
      () {
        const code = r'''
// GENERATED CODE - DO NOT MODIFY BY HAND
// Original pattern note: '😀' and '\uD800'
/* Nested block comment /* '\uD800' */ '🎉' */
import 'package:re2dart/re2dart.dart';

const ScannerTable scannerTable = ScannerTable.equivalenceStride(
  classCount: 3,
  registerCount: 0,
  acceptRuleCount: 1,
  needsMarker: false,
  asciiEc: '\u0000\u0001\u0002\u7FFF',
  bmpHigh: '\u0000\u0001',
  bmpLow: '\u0000\u0001\u7FFE',
  astralRanges: '\u0000',
  startStates: '\u0000\u0000\u0000\u0000',
  transitions: '\u0000\u0001\u0002',
  acceptRules: '\u7FFF\u0000',
  eofAcceptRules: '\u7FFF\u0000',
  saveMarker: '\u0000\u0000',
  tagCmdOffsets: '\u0000',
  tagCmdOps: '',
  ruleMeta: '\u7FFF\u0000\u0000',
  captureMeta: '',
);
''';
        expectSurrogateSafe15BitDartTables(code);
      },
    );

    test(
      'accepts realistic part-of scanner output with equivalenceStride and rowDisplacement 0x7FFF sentinel',
      () {
        const code = r'''
// GENERATED CODE - DO NOT MODIFY BY HAND
part of 'calc_scanner.dart';

final class _$CalcScanner extends CalcScanner {
  static const _strideTable = ScannerTable.equivalenceStride(
    classCount: 3,
    registerCount: 0,
    acceptRuleCount: 1,
    needsMarker: false,
    asciiEc: '\u0000\u0001\u7FFF',
    bmpHigh: '\u0000',
    bmpLow: '\u0000',
    astralRanges: '',
    startStates: '\u0000\u0000\u0000\u0000',
    transitions: '\u0000\u0001\u0002',
    acceptRules: '\u7FFF\u0000',
    eofAcceptRules: '\u7FFF\u0000',
    saveMarker: '\u0000\u0000',
    tagCmdOffsets: '\u0000',
    tagCmdOps: '',
    ruleMeta: '\u7FFF\u0000\u0000',
    captureMeta: '',
  );

  static const _table = ScannerTable.rowDisplacement(
    classCount: 3,
    registerCount: 0,
    acceptRuleCount: 1,
    needsMarker: false,
    asciiEc: '\u0000\u0001\u7FFF',
    bmpHigh: '\u0000',
    bmpLow: '\u0000',
    astralRanges: '',
    startStates: '\u0000\u0000\u0000\u0000',
    base: '\u0000\u0001',
    defaultState: '\u7FFF\u0000',
    check: '\u0000\u7FFF',
    next: '\u0001\u7FFF',
    sentinel: 0x7FFF,
    acceptRules: '\u7FFF\u0000',
    eofAcceptRules: '\u7FFF\u0000',
    saveMarker: '\u0000\u0000',
    tagCmdOffsets: '\u0000',
    tagCmdOps: '',
    ruleMeta: '\u7FFF\u0000\u0000',
    captureMeta: '',
  );

  ScannerTable get table => _table;
  ScannerTable get strideTable => _strideTable;
}
''';
        expectSurrogateSafe15BitDartTables(code);
      },
    );

    test(
      'accepts combined scanner file with import, part, @ScanRule / @re2dart.ScanRule emoji patterns, and safe ScannerTable',
      () {
        const code = r'''
import 'package:re2dart/re2dart.dart' as re2dart;

part 'emoji_scanner.g.dart';

abstract class EmojiScanner {
  @ScanRule(r'😀+')
  void onEmoji();

  @ScanRule.string('🎉')
  void onParty();

  @re2dart.ScanRule(r'\u{1F600}', caseSensitive: false)
  void onGrin();

  @re2dart.ScanRule.string('🚀')
  void onRocket();
}

const _table = re2dart.ScannerTable.rowDisplacement(
  classCount: 2,
  registerCount: 0,
  acceptRuleCount: 4,
  needsMarker: false,
  asciiEc: '\u0000\u0001',
  bmpHigh: '\u0000',
  bmpLow: '\u0000',
  astralRanges: '\u0001\u7FFF',
  startStates: '\u0000\u0000\u0000\u0000',
  base: '\u0000',
  defaultState: '\u7FFF',
  check: '\u7FFF',
  next: '\u7FFF',
  sentinel: 0x7FFF,
  acceptRules: '\u7FFF',
  eofAcceptRules: '\u7FFF',
  saveMarker: '\u0000',
  tagCmdOffsets: '\u0000',
  tagCmdOps: '',
  ruleMeta: '\u7FFF\u0000\u0000',
  captureMeta: '',
);
''';
        expectSurrogateSafe15BitDartTables(code);
      },
    );

    test(
      'accepts all 8 Dart string forms at 0x7FFF boundary, valid escapes, multiline edge cases, nested comments, and safe interpolations',
      () {
        final code = [
          '#!/usr/bin/env dart',
          "// line comment with '\uD800' and '😀'",
          "/* outer /* inner '\uD800' */ '😀' */",
          r'''const _s1 = '\u0000\u7FFF\u{0}\u{7FFF}\x00\xFF\n\r\t\b\f\v\\\'\"\$';''',
          r'const _s2 = "\u7FFF\u{7FFF}\0\z\X41\U0041";',
          "const _s3 = '''\n\\u7FFF''';",
          "const _s4 = ''' \t\r\n\\u7FFF''';",
          "const _s5 = '''\r\\u7FFF''';",
          'const _s6 = """\n\\u{7FFF}""";',
          r"const _r1 = r'abc翿' r'\uD800';",
          r'const _r2 = r"abc翿" r"\uDFFF";',
          "const _r3 = r'''\nabc翿\\uD800''';",
          'const _r4 = r""" \t\n'
              'abc翿\\uD800""";',
          r"const _adjRaw = 'a'r'\uD800';",
          r"const _adjRawComment = 'a'/*c*/r'\uD800';",
          // Dart-VM-exact 5-quote closers & escaped quote before closing '''.
          "const _q1 = '''''a''''';",
          'const _q2 = """""a""""";',
          "const _q3 = r'''''a''''';",
          "const _q4 = '''\\u0001''''';",
          "const _q5 = '''\\u0001\\'''';",
          r'''String _interp(int x) => 'ok $x ${1 + 2} ${"safe"}';''',
          r"const _t = ScannerTable(asciiEc: '\u7FFF');",
        ].join('\n');
        expectSurrogateSafe15BitDartTables(code);

        // Optional UTF-8 BOM at offset 0 is also accepted.
        expectSurrogateSafe15BitDartTables(
          "\uFEFFconst _t = ScannerTable(asciiEc: '\\u7FFF');",
        );
      },
    );

    test(
      'rejects > 0x7FFF across all 8 string forms, escapes, multiline edge cases, bare-CR comments, raw-prefix boundaries, and interpolations',
      () {
        const prefix = r"const _t = ScannerTable(asciiEc: '\u0001'); ";
        final cases = <(String, String, String)>[
          // Non-raw single-quoted: 0x8000, surrogates, 0xFFFF, astral escapes, raw emoji, identity escape.
          ('single \\u8000', r"const s = '\u8000';", '0x8000'),
          ('single \\uD800', r"const s = '\uD800';", '0xD800'),
          ('single \\uDFFF', r"const s = '\uDFFF';", '0xDFFF'),
          ('single \\uFFFF', r"const s = '\uFFFF';", '0xFFFF'),
          ('single \\u{8000}', r"const s = '\u{8000}';", '0x8000'),
          ('single \\u{1F600}', r"const s = '\u{1F600}';", '0xD83D'),
          ('single \\u{10FFFF}', r"const s = '\u{10FFFF}';", '0xDBFF'),
          ('single literal emoji', "const s = '😀';", '0xD83D'),
          ('single identity escape emoji', r"const s = '\😀';", '0xD83D'),
          // Non-raw double-quoted.
          ('double \\u8000', r'const s = "\u8000";', '0x8000'),
          ('double \\uD800', r'const s = "\uD800";', '0xD800'),
          ('double \\uDFFF', r'const s = "\uDFFF";', '0xDFFF'),
          ('double \\uFFFF', r'const s = "\uFFFF";', '0xFFFF'),
          ('double literal emoji', 'const s = "😀";', '0xD83D'),
          // Non-raw triple-single & triple-double quoted + multiline edge cases.
          ('triple-single \\u8000', "const s = '''\\u8000''';", '0x8000'),
          ('triple-single \\uD800', "const s = '''\\uD800''';", '0xD800'),
          ('triple-single \\uDFFF', "const s = '''\\uDFFF''';", '0xDFFF'),
          ('triple-single \\uFFFF', "const s = '''\\uFFFF''';", '0xFFFF'),
          ('triple-single emoji', "const s = '''😀''';", '0xD83D'),
          (
            'triple-single leading-newline + \\u8000',
            "const s = ''' \r\n\\u8000''';",
            '0x8000',
          ),
          (
            'triple-single non-stripped high char before newline',
            "const s = '''\\u8000\n\\u7FFF''';",
            '0x8000',
          ),
          ('triple-double \\u8000', 'const s = """\\u8000""";', '0x8000'),
          ('triple-double \\uD800', 'const s = """\\uD800""";', '0xD800'),
          ('triple-double \\uDFFF', 'const s = """\\uDFFF""";', '0xDFFF'),
          ('triple-double \\uFFFF', 'const s = """\\uFFFF""";', '0xFFFF'),
          ('triple-double emoji', 'const s = """😀""";', '0xD83D'),
          // Raw 4 forms: literal 0x8000 (耀), literal 0xFFFF, literal astral emoji,
          // plus in-memory raw lone surrogates (0xD800 / 0xDFFF).
          ('raw single 0x8000', "const s = r'耀';", '0x8000'),
          ('raw single 0xFFFF', "const s = r'\uFFFF';", '0xFFFF'),
          ('raw single emoji', "const s = r'😀';", '0xD83D'),
          ('raw single in-memory 0xD800', "const s = r'\uD800';", '0xD800'),
          ('raw double 0x8000', 'const s = r"耀";', '0x8000'),
          ('raw double 0xFFFF', 'const s = r"\uFFFF";', '0xFFFF'),
          ('raw double emoji', 'const s = r"😀";', '0xD83D'),
          ('raw double in-memory 0xDFFF', 'const s = r"\uDFFF";', '0xDFFF'),
          ('raw triple-single 0x8000', "const s = r'''耀''';", '0x8000'),
          ('raw triple-single 0xFFFF', "const s = r'''\uFFFF''';", '0xFFFF'),
          ('raw triple-single emoji', "const s = r'''😀''';", '0xD83D'),
          ('raw triple-double 0x8000', 'const s = r"""耀""";', '0x8000'),
          ('raw triple-double 0xFFFF', 'const s = r"""\uFFFF""";', '0xFFFF'),
          ('raw triple-double emoji', 'const s = r"""😀""";', '0xD83D'),
          // Preceding-char guard: `0r'...'` and `str'...'` must NOT enter raw mode.
          ('digit before r is not raw', r"final x = 0r'\uD800';", '0xD800'),
          (
            'identifier ending in r is not raw',
            r"final x = str'\uD800';",
            '0xD800',
          ),
          // Dart-VM-exact 5-quote / adjacent quote closers hiding surrogate.
          (
            '5-quote triple-single \\uD800',
            "const s = '''''\\uD800''''';",
            '0xD800',
          ),
          (
            'adjacent single after triple-single',
            "const s = '''\\u0001''''\\uD800';",
            '0xD800',
          ),
          (
            'adjacent double after triple-double',
            'const s = """\\u0001""""\\uD800";',
            '0xD800',
          ),
          // Bare-CR terminates // line comments in Dart.
          (
            'bare-CR ends // line comment',
            "// comment\rconst s = '\\uD800';",
            '0xD800',
          ),
          // String interpolations hiding > 0x7FFF.
          (
            'interpolation nested single string',
            r"""String f() => 'ok ${'\uD800'}';""",
            '0xD800',
          ),
          (
            'interpolation brace inside nested string',
            r"""String f() => '${"}"}\uD800';""",
            '0xD800',
          ),
          (
            'triple interpolation nested triple-double',
            'String f() => \'\'\'a\${"""\\u8000"""}b\'\'\';',
            '0x8000',
          ),
        ];

        for (final (label, snippet, expectedHex) in cases) {
          expect(
            () => expectSurrogateSafe15BitDartTables('$prefix$snippet'),
            throwsA(
              isA<TestFailure>().having(
                (e) => e.message,
                'message',
                contains(expectedHex),
              ),
            ),
            reason: 'Should reject $label with $expectedHex',
          );
        }
      },
    );

    test(
      'fails cleanly with TestFailure on malformed comments, strings, escapes, interpolations, directives, and @ScanRule annotations',
      () {
        const prefix = r"const _t = ScannerTable(asciiEc: '\u0001'); ";
        final malformedWithTable = <String>[
          '/* outer /* inner */ unclosed',
          "const s = 'unterminated",
          "const s = r'unterminated",
          "const s = '''unterminated",
          "const s = 'a\nb';",
          r"const s = '\u0001\",
          // 4 trailing quotes on a triple-quoted string is a Dart syntax error.
          "const s = ''''a'''';",
          "const s = ''''\\uD800'''';",
          "const s = '''\\u0001'''';",
          r"const s = '\uZZZZ';",
          r"const s = '\u123';",
          r"const s = '\u{110000}';",
          r"const s = '\u{}';",
          r"const s = '\u{0000001}';",
          r"const s = '\u{1234';",
          "const s = '\\u{1234\n}';",
          r"const s = '\xGG';",
          r"const s = '\x1';",
          r"const s = 'bad ${1 + 2';",
          r"const s = 'bad ${1 + 2",
          r"const s = 'bad $';",
          r"const s = 'bad $$';",
          r"const s = 'bad $1';",
          "@ScanRule('😀'",
          "@ScanRule('😀';",
        ];

        for (final bad in malformedWithTable) {
          expect(
            () => expectSurrogateSafe15BitDartTables('$prefix$bad'),
            throwsA(
              isA<TestFailure>().having(
                (e) => e.message,
                'message',
                isNot(contains('ScannerTable')),
              ),
            ),
            reason: 'Should reject malformed input cleanly: $bad',
          );
        }

        // Unterminated top-level directive (bare) fails cleanly with TestFailure.
        expect(
          () => expectSurrogateSafe15BitDartTables("import 'a.dart'"),
          throwsA(isA<TestFailure>()),
        );
        // Unterminated directive rolls back instead of skipping its own URI or
        // swallowing subsequent ScannerTable string literals.
        expect(
          () => expectSurrogateSafe15BitDartTables(
            "import 'emoji_😀.dart'\n$prefix",
          ),
          throwsA(
            isA<TestFailure>().having(
              (e) => e.message,
              'message',
              contains('0xD83D'),
            ),
          ),
        );
        expect(
          () => expectSurrogateSafe15BitDartTables(
            "import 'a.dart'\nconst _t = ScannerTable(asciiEc: '\\uD800');",
          ),
          throwsA(
            isA<TestFailure>().having(
              (e) => e.message,
              'message',
              contains('0xD800'),
            ),
          ),
        );
        // Unclosed @ScanRule before a class body fails cleanly (no swallowing).
        expect(
          () => expectSurrogateSafe15BitDartTables(
            "@ScanRule('😀'\nclass C { static const _t = ScannerTable(asciiEc: '\\u0001'); }",
          ),
          throwsA(
            isA<TestFailure>().having(
              (e) => e.message,
              'message',
              isNot(contains('ScannerTable')),
            ),
          ),
        );
      },
    );

    test(
      'skips valid top-level directives (library/import/export/part/part of) and exact @ScanRule annotations',
      () {
        const mainUnit = r'''
library my_scanner;

@deprecated
import 'foo_😀.dart' if (dart.library.io == '😀') 'bar_😀.dart' show X;
import 'a_😀' 'b_🎉.dart';
import r'raw_😀.dart' deferred as p hide Z;
@Deprecated('old')
export 'baz_😀.dart';
part 'qux_😀.dart';

abstract class S {
  @ScanRule(r'😀')
  void a();

  @ScanRule.string('😀' '🎉', caseSensitive: false)
  void b();

  @re2dart.ScanRule.string(('🚀'))
  void c();

  @ScanRule(/* ) */ r'😀')
  void d();
}

const _t = ScannerTable(asciiEc: '\u0001');
''';
        expectSurrogateSafe15BitDartTables(mainUnit);

        const partUnit = r'''
part of 'main_😀.dart';

const _t = ScannerTable(asciiEc: '\u0001');
''';
        expectSurrogateSafe15BitDartTables(partUnit);
      },
    );

    test(
      'rejects non-directive keyword tricks, non-@ScanRule annotations, regular ScanRule calls, and all other non-table > 0x7FFF strings',
      () {
        const prefix = r"const _t = ScannerTable(asciiEc: '\u0001'); ";
        final cases = <(String, String, String)>[
          // Non-directive keyword tricks.
          ('top-level final import', r"final import = '\uD800';", '0xD800'),
          (
            'function-body final part',
            r"void f() { final part = '\uD800'; }",
            '0xD800',
          ),
          (
            'class-field final export',
            r"class C { final export = '\uD800'; }",
            '0xD800',
          ),
          (
            'directive after declaration',
            "const _x = 1; import 'emoji_😀.dart';",
            '0xD83D',
          ),
          (
            'interpolated directive URI',
            r'''import '${"\uD800"}.dart';''',
            '0xD800',
          ),
          (
            'interpolated conditional directive URI',
            r'''import 'a.dart' if (dart.library.io == '${"\uD800"}') 'b.dart';''',
            '0xD800',
          ),
          (
            'metadata before directive with surrogate',
            r"@OtherAnnotation('\uD800') import 'ok.dart';",
            '0xD800',
          ),
          // Non-@ScanRule annotations and regular calls.
          (
            '@OtherAnnotation',
            r"@OtherAnnotation('\uD800') class C {}",
            '0xD800',
          ),
          ('@pragma', r"@pragma('\uD800') class C {}", '0xD800'),
          (
            '@ScanRule.other',
            r"@ScanRule.other('\uD800') class C {}",
            '0xD800',
          ),
          (
            '@re2dart.ScanRule.other',
            r"@re2dart.ScanRule.other('\uD800') class C {}",
            '0xD800',
          ),
          (
            '@a.b.ScanRule',
            r"@a.b.ScanRule('\uD800') class C {}",
            '0xD800',
          ),
          (
            '@ScanRule.ScanRule',
            r"@ScanRule.ScanRule('\uD800') class C {}",
            '0xD800',
          ),
          (
            'regular ScanRule call',
            r"const r = ScanRule('\uD800');",
            '0xD800',
          ),
          (
            'prefixed ScanRule call',
            r"const r = re2dart.ScanRule('\uD800');",
            '0xD800',
          ),
          (
            'interpolated @ScanRule argument',
            r'''@ScanRule('${"\uD800"}') class C {}''',
            '0xD800',
          ),
          (
            'nested ScannerTable call inside @ScanRule',
            r"@ScanRule(ScannerTable(asciiEc: '\uD800')) class C {}",
            '0xD800',
          ),
          // Arbitrary non-directive, non-@ScanRule strings anywhere else.
          ('top-level const helper', r"const _msg = '\u8000';", '0x8000'),
          ('class field emoji', "class C { final s = '😀'; }", '0xD83D'),
          (
            'local variable in function',
            r"String f() { final s = '\uFFFF'; return s; }",
            '0xFFFF',
          ),
          (
            'function arrow body emoji',
            "String describe() => 'Runtime message 😀';",
            '0xD83D',
          ),
        ];

        for (final (label, snippet, expectedHex) in cases) {
          // Place directives/metadata-before-directive at top of unit so the
          // preamble parser actually inspects them.
          final code = label.contains('directive') && !label.contains('after')
              ? '$snippet\n$prefix'
              : '$prefix\n$snippet';
          expect(
            () => expectSurrogateSafe15BitDartTables(code),
            throwsA(
              isA<TestFailure>().having(
                (e) => e.message,
                'message',
                contains(expectedHex),
              ),
            ),
            reason: 'Should reject $label with $expectedHex',
          );
        }
      },
    );

    test(
      'rejects missing or spoofed ScannerTable references',
      () {
        final missingOrSpoofed = <String>[
          '',
          '// nothing here',
          "const s = 'abc';",
          "// ScannerTable\nconst s = 'a';",
          "/* ScannerTable */\nconst s = 'a';",
          "const s = 'ScannerTable';",
          r"String f(Object x) => '${ScannerTable}';",
          r"const s = '${ScannerTable}';",
          r"const s = '$ScannerTable';",
          "const sym = #ScannerTable;\nconst s = 'a';",
          "const sym = #re2dart.ScannerTable;\nconst s = 'a';",
          "import 'pkg.dart' show ScannerTable;\nconst s = 'a';",
          "export 'pkg.dart' show ScannerTable;\nconst s = 'a';",
          "part of ScannerTable;\nconst s = 'a';",
          "library ScannerTable;\nconst s = 'a';",
          "@ScanRule('ScannerTable')\nconst s = 'a';",
          "@ScanRule(ScannerTable)\nconst s = 'a';",
        ];

        for (final bad in missingOrSpoofed) {
          expect(
            () => expectSurrogateSafe15BitDartTables(bad),
            throwsA(
              isA<TestFailure>().having(
                (e) => e.message,
                'message',
                contains('ScannerTable'),
              ),
            ),
            reason: 'Should reject missing/spoofed ScannerTable: $bad',
          );
        }
      },
    );

    test(
      'rejects ScannerTable with zero non-skipped string literals (non-vacuity)',
      () {
        final zeroStringCases = <String>[
          "import 'a.dart';\n@ScanRule('a')\nclass C { ScannerTable? table; }",
          "// '\\u0001'\n/* '\\u0002' */\nclass C { ScannerTable? table; }",
          'const _t = ScannerTable();',
          'import \'a.dart\';\n@ScanRule(\'\${"safe"}\')\nconst _t = ScannerTable();',
          "@ScanRule(foo('safe'))\nconst _t = ScannerTable();",
        ];

        for (final bad in zeroStringCases) {
          expect(
            () => expectSurrogateSafe15BitDartTables(bad),
            throwsA(
              isA<TestFailure>().having(
                (e) => e.message,
                'message',
                isNot(contains('ScannerTable')),
              ),
            ),
            reason: 'Should reject zero non-skipped string literals: $bad',
          );
        }
      },
    );

    test(
      'caps recursive string interpolation nesting depth cleanly as TestFailure while accepting moderate depth',
      () {
        String buildNestedInterpolation(int depth) {
          final buf = StringBuffer(
            "const _t = ScannerTable(asciiEc: '\\u0001');\nString f() => ",
          );
          for (var i = 0; i < depth; i++) {
            buf.write("'a\${");
          }
          buf.write("'\\u7FFF'");
          for (var i = 0; i < depth; i++) {
            buf.write("}'");
          }
          buf.write(';');
          return buf.toString();
        }

        // Moderate depth (20) passes cleanly.
        expectSurrogateSafe15BitDartTables(buildNestedInterpolation(20));

        // Excessive depth (600 > 512) fails cleanly as TestFailure (no
        // StackOverflowError).
        expect(
          () =>
              expectSurrogateSafe15BitDartTables(buildNestedInterpolation(600)),
          throwsA(
            isA<TestFailure>().having(
              (e) => e.message,
              'message',
              contains('nesting depth'),
            ),
          ),
        );
      },
    );

    test(
      'skips valid Dart 3 .new and balanced {...} directive metadata before non-ASCII URIs while rejecting unsafe or malformed metadata',
      () {
        const validDart3MetadataUnit = r'''
import 'dart:core';
import 'dart:core' as core;

@Deprecated.new('old')
import 'emoji_😀.dart' as e1;
@core.Deprecated.new('old')
import 'emoji_😀.dart' as e2;
@MyMeta<int>.new()
import 'emoji_😀.dart' as e3;
@pragma('vm:test', const {'k': 'v'})
import 'emoji_😀.dart' as e4;
@MyMeta({1, 2})
import 'emoji_😀.dart' as e5;
@MyMeta<(int, {String a})>()
import 'emoji_😀.dart' as e6;
@MyMeta<void Function({int a})>()
import 'emoji_😀.dart' as e7;

class MyMeta<T> {
  const MyMeta([Object? value]);
}

const _t = ScannerTable(asciiEc: '\u0001');
''';
        expectSurrogateSafe15BitDartTables(validDart3MetadataUnit);

        const prefix = r"const _t = ScannerTable(asciiEc: '\u0001');";
        // Unsafe strings inside metadata annotations are NEVER skipped.
        final unsafeMetadataCases = <(String, String)>[
          (
            'pragma map value emoji',
            "@pragma('vm:test', const {'k': '😀'})\nimport 'ok.dart';\n$prefix",
          ),
          (
            'Deprecated.new emoji message',
            "@Deprecated.new('😀')\nimport 'ok.dart';\n$prefix",
          ),
          // @new without a preceding '.' must remain rejected as a reserved word.
          (
            'bare @new before emoji import',
            "@new\nimport 'emoji_😀.dart';\n$prefix",
          ),
          (
            'bare @new() before emoji import',
            "@new()\nimport 'emoji_😀.dart';\n$prefix",
          ),
          // Fail-closed on malformed unbalanced braces / parens / semicolons.
          (
            'unclosed brace in paren args',
            "@MyMeta({)\nimport 'emoji_😀.dart';\n$prefix",
          ),
          (
            'mismatched rBrace in paren args',
            "@MyMeta(})\nimport 'emoji_😀.dart';\n$prefix",
          ),
          (
            'interleaved brace and paren in args',
            "@MyMeta({(})\nimport 'emoji_😀.dart';\n$prefix",
          ),
          (
            'unclosed brace in type args',
            "@MyMeta<{>()\nimport 'emoji_😀.dart';\n$prefix",
          ),
          (
            'mismatched rBrace in type args',
            "@MyMeta<}>()\nimport 'emoji_😀.dart';\n$prefix",
          ),
          (
            'semicolon inside map metadata',
            "@MyMeta(const {'k': 'v'};\nimport 'emoji_😀.dart';\n$prefix",
          ),
        ];

        for (final (label, code) in unsafeMetadataCases) {
          expect(
            () => expectSurrogateSafe15BitDartTables(code),
            throwsA(
              isA<TestFailure>().having(
                (e) => e.message,
                'message',
                contains('0xD83D'),
              ),
            ),
            reason: 'Should reject $label with 0xD83D',
          );
        }
      },
    );
  });

  // -------------------------------------------------------------------------
  // Group 7: RegExpOracleResult & expectMatchesRegExpOracle
  // -------------------------------------------------------------------------
  group('7. RegExpOracleResult & expectMatchesRegExpOracle', () {
    test('passes when both oracle and actual are null', () {
      expectMatchesRegExpOracle(r'\d+', 'abc', 0, null);
    });

    test(
      'passes for numbered and named captures including empty vs unmatched null',
      () {
        expectMatchesRegExpOracle(
          r'(?<word>[a-z]+)(?<opt>\d+)?(?<emp>x*)',
          'abc!',
          0,
          const E2eIrMatch(
            ruleId: 0,
            start: 0,
            end: 3,
            captures: [(0, 3), null, (3, 3)],
            namedCaptures: {'word': (0, 3), 'opt': null, 'emp': (3, 3)},
          ),
        );
      },
    );

    test(
      'allows capture inside trailing lookahead where span end > actual.end',
      () {
        expectMatchesRegExpOracle(
          r'a(?=(b+))',
          'abbb',
          0,
          const E2eIrMatch(
            ruleId: 0,
            start: 0,
            end: 1,
            captures: [(1, 4)],
          ),
        );
      },
    );

    test('handles sticky mid-surrogate step-back and fallback parity', () {
      expectMatchesRegExpOracle(
        r'.',
        '😀',
        1,
        const E2eIrMatch(ruleId: 0, start: 0, end: 2),
        unicode: true,
        dotAll: true,
      );
      expectMatchesRegExpOracle(
        r'\B',
        'a😀',
        2,
        const E2eIrMatch(ruleId: 0, start: 2, end: 2),
        unicode: true,
      );
    });

    test('honors unicode, caseSensitive, multiLine, and dotAll flags', () {
      expectMatchesRegExpOracle(
        r'.',
        '😀',
        1,
        const E2eIrMatch(ruleId: 0, start: 1, end: 2),
        unicode: false,
      );
      expectMatchesRegExpOracle(
        r'abc',
        'ABC',
        0,
        const E2eIrMatch(ruleId: 0, start: 0, end: 3),
        caseSensitive: false,
      );
      expectMatchesRegExpOracle(
        r'^foo',
        'x\nfoo',
        2,
        const E2eIrMatch(ruleId: 0, start: 2, end: 5),
        multiLine: true,
      );
      expectMatchesRegExpOracle(
        r'a.b',
        'a\nb',
        0,
        const E2eIrMatch(ruleId: 0, start: 0, end: 3),
        dotAll: true,
      );
    });

    test('RegExpOracleResult value equality, hashCode, and toString', () {
      const r1 = RegExpOracleResult(
        start: 0,
        end: 2,
        text: 'ab',
        groups: ['a', null],
        namedGroups: {'x': 'a', 'y': null},
      );
      const r2 = RegExpOracleResult(
        start: 0,
        end: 2,
        text: 'ab',
        groups: ['a', null],
        namedGroups: {'y': null, 'x': 'a'},
      );
      const r3 = RegExpOracleResult(
        start: 0,
        end: 2,
        text: 'ab',
        groups: ['a', null],
        namedGroups: {'z': null, 'x': 'a'},
      );
      expect(r1, equals(r2));
      expect(r1.hashCode, equals(r2.hashCode));
      expect(r1, isNot(equals(r3)));
      expect(r1.toString(), contains('text: "ab"'));

      // Match result lists/maps from RegExpOracleResult.matchAsPrefix are unmodifiable.
      final live = RegExpOracleResult.matchAsPrefix(
        r'(?<word>[a-z]+)',
        'abc',
        0,
      )!;
      expect(() => live.groups[0] = 'mutated', throwsUnsupportedError);
      expect(
        () => live.namedGroups['word'] = 'mutated',
        throwsUnsupportedError,
      );
    });

    test('rejects null vs non-null mismatch in both directions', () {
      expect(
        () => expectMatchesRegExpOracle(
          r'\d+',
          'abc',
          0,
          const E2eIrMatch(ruleId: 0, start: 0, end: 1),
        ),
        throwsA(isA<TestFailure>()),
      );
      expect(
        () => expectMatchesRegExpOracle(r'\d+', '123', 0, null),
        throwsA(isA<TestFailure>()),
      );
    });

    test(
      'rejects wrong start, wrong end, wrong capture count/text, and null vs empty',
      () {
        expect(
          () => expectMatchesRegExpOracle(
            r'\d+',
            'a12',
            1,
            const E2eIrMatch(ruleId: 0, start: 0, end: 3),
          ),
          throwsA(isA<TestFailure>()),
        );
        expect(
          () => expectMatchesRegExpOracle(
            r'\d+',
            '123',
            0,
            const E2eIrMatch(ruleId: 0, start: 0, end: 2),
          ),
          throwsA(isA<TestFailure>()),
        );
        expect(
          () => expectMatchesRegExpOracle(
            r'(\d+)',
            '123',
            0,
            const E2eIrMatch(ruleId: 0, start: 0, end: 3),
          ),
          throwsA(isA<TestFailure>()),
        );
        expect(
          () => expectMatchesRegExpOracle(
            r'(\d+)',
            '123',
            0,
            const E2eIrMatch(ruleId: 0, start: 0, end: 3, captures: [(0, 2)]),
          ),
          throwsA(isA<TestFailure>()),
        );
        expect(
          () => expectMatchesRegExpOracle(
            r'(x)?a',
            'a',
            0,
            const E2eIrMatch(ruleId: 0, start: 0, end: 1, captures: [(0, 0)]),
          ),
          throwsA(isA<TestFailure>()),
        );
        expect(
          () => expectMatchesRegExpOracle(
            r'(x*)a',
            'a',
            0,
            const E2eIrMatch(ruleId: 0, start: 0, end: 1, captures: [null]),
          ),
          throwsA(isA<TestFailure>()),
        );
      },
    );

    test(
      'rejects out-of-bounds capture spans and mismatched namedCaptures',
      () {
        // s < actual.start
        expect(
          () => expectMatchesRegExpOracle(
            r'(a)',
            'aa',
            1,
            const E2eIrMatch(ruleId: 0, start: 1, end: 2, captures: [(0, 1)]),
          ),
          throwsA(isA<TestFailure>()),
        );
        // e < s
        expect(
          () => expectMatchesRegExpOracle(
            r'(a)',
            'a',
            0,
            const E2eIrMatch(ruleId: 0, start: 0, end: 1, captures: [(1, 0)]),
          ),
          throwsA(isA<TestFailure>()),
        );
        // e > input.length
        expect(
          () => expectMatchesRegExpOracle(
            r'(a)',
            'a',
            0,
            const E2eIrMatch(ruleId: 0, start: 0, end: 1, captures: [(0, 5)]),
          ),
          throwsA(isA<TestFailure>()),
        );
        // missing named capture
        expect(
          () => expectMatchesRegExpOracle(
            r'(?<n>a)',
            'a',
            0,
            const E2eIrMatch(ruleId: 0, start: 0, end: 1, captures: [(0, 1)]),
          ),
          throwsA(isA<TestFailure>()),
        );
        // extra named capture
        expect(
          () => expectMatchesRegExpOracle(
            r'(?<n>a)',
            'a',
            0,
            const E2eIrMatch(
              ruleId: 0,
              start: 0,
              end: 1,
              captures: [(0, 1)],
              namedCaptures: {'n': (0, 1), 'extra': null},
            ),
          ),
          throwsA(isA<TestFailure>()),
        );
        // named capture span missing from numbered captures (same text, different span)
        expect(
          () => expectMatchesRegExpOracle(
            r'a(?<x>a)a',
            'aaa',
            0,
            const E2eIrMatch(
              ruleId: 0,
              start: 0,
              end: 3,
              captures: [(0, 1)],
              namedCaptures: {'x': (2, 3)},
            ),
          ),
          throwsA(isA<TestFailure>()),
        );
        // duplicate named capture claiming same span twice when captures has distinct spans
        expect(
          () => expectMatchesRegExpOracle(
            r'(?<x>a)(?<y>a)',
            'aa',
            0,
            const E2eIrMatch(
              ruleId: 0,
              start: 0,
              end: 2,
              captures: [(0, 1), (1, 2)],
              namedCaptures: {'x': (0, 1), 'y': (0, 1)},
            ),
          ),
          throwsA(isA<TestFailure>()),
        );
        // nested named captures sharing the same span pass when captures contains both
        expectMatchesRegExpOracle(
          r'(?<outer>(?<inner>a))',
          'a',
          0,
          const E2eIrMatch(
            ruleId: 0,
            start: 0,
            end: 1,
            captures: [(0, 1), (0, 1)],
            namedCaptures: {'outer': (0, 1), 'inner': (0, 1)},
          ),
        );
      },
    );
  });

  // -------------------------------------------------------------------------
  // Group 8: expectSourceSpanFormatException, E2eWorkspacePaths & Results
  // -------------------------------------------------------------------------
  group('8. expectSourceSpanFormatException, E2eWorkspacePaths & Results', () {
    test(
      'expectSourceSpanFormatException validates offset, length, and message',
      () {
        final file = SourceFile.fromString('abc(?<=x)def');
        expectSourceSpanFormatException(
          () => throw SourceSpanFormatException(
            'Lookbehind is not supported',
            file.span(3, 7),
          ),
          expectedOffset: 3,
          expectedLength: 4,
          messageContains: 'Lookbehind',
        );
        expectSourceSpanFormatException(
          () => throw SourceSpanFormatException(
            'Lookbehind is not supported',
            file.span(3, 7),
          ),
          messageContains: matches(RegExp(r'Lookbehind.*supported')),
        );
      },
    );

    test(
      'expectSourceSpanFormatException fails on non-throw, wrong exception type, or span/message mismatch',
      () {
        final file = SourceFile.fromString('abcdef');
        expect(
          () => expectSourceSpanFormatException(() {}),
          throwsA(isA<TestFailure>()),
        );
        expect(
          () => expectSourceSpanFormatException(
            () => throw const FormatException('plain'),
          ),
          throwsA(isA<TestFailure>()),
        );
        expect(
          () => expectSourceSpanFormatException(
            () => throw SourceSpanFormatException('msg', file.span(1, 3)),
            expectedOffset: 2,
          ),
          throwsA(isA<TestFailure>()),
        );
        expect(
          () => expectSourceSpanFormatException(
            () => throw SourceSpanFormatException('msg', file.span(1, 3)),
            expectedLength: 5,
          ),
          throwsA(isA<TestFailure>()),
        );
        expect(
          () => expectSourceSpanFormatException(
            () => throw SourceSpanFormatException('msg', file.span(1, 3)),
            messageContains: 'other',
          ),
          throwsA(isA<TestFailure>()),
        );
        expect(
          () => expectSourceSpanFormatException(
            () => throw SourceSpanFormatException('msg', null),
            expectedOffset: 0,
          ),
          throwsA(isA<TestFailure>()),
        );
      },
    );

    test(
      'E2eWorkspacePaths resolves workspaceRoot, re2dartPackageDir, e2ePackageDir, and package_config.json',
      () {
        final root = E2eWorkspacePaths.workspaceRoot;
        final rootPubspec = File(p.join(root, 'pubspec.yaml'));
        expect(rootPubspec.existsSync(), isTrue);
        expect(
          RegExp(
            r'^workspace\s*:',
            multiLine: true,
          ).hasMatch(rootPubspec.readAsStringSync()),
          isTrue,
        );
        expect(
          FileSystemEntity.typeSync(p.join(root, '.git')),
          isNot(equals(FileSystemEntityType.notFound)),
        );
        expect(
          E2eWorkspacePaths.re2dartPackageDir,
          equals(p.join(root, 're2dart')),
        );
        expect(
          E2eWorkspacePaths.e2ePackageDir,
          equals(p.join(root, 're2dart')),
        );
        expect(
          File(E2eWorkspacePaths.e2ePackageConfigPath).existsSync(),
          isTrue,
        );
        expect(E2eWorkspacePaths.tempPackageName, equals('re2dart_e2e_temp'));
      },
    );

    test(
      'runDartScript enforces assert(...) by default, supports enableAsserts: false, and forwards CLI flags verbatim',
      () async {
        final failedAssert = await E2eWorkspacePaths.runDartScript('''
void main() {
  assert(false, 'ASSERT_TRIGGERED');
}
''');
        expect(failedAssert.succeeded, isFalse);
        expect(failedAssert.stderr, contains('ASSERT_TRIGGERED'));

        final disabledAssert = await E2eWorkspacePaths.runDartScript('''
void main() {
  assert(false, 'ASSERT_TRIGGERED');
  print('SKIPPED_OK');
}
''', enableAsserts: false);
        expect(disabledAssert.succeeded, isTrue);
        expect(disabledAssert.stdout.trim(), equals('SKIPPED_OK'));

        const cliFlags = ['--help', '--mode=json', '--check', '-o', 'out.dart'];
        final flagPassthrough = await E2eWorkspacePaths.runDartScript('''
import 'dart:convert';
void main(List<String> args) {
  assert(args.length == 5, 'expected 5 flags');
  print(jsonEncode(args));
}
''', scriptArgs: cliFlags);
        expect(
          flagPassthrough.succeeded,
          isTrue,
          reason: 'stderr: ${flagPassthrough.stderr}',
        );
        expect(jsonDecode(flagPassthrough.stdout.trim()), equals(cliFlags));
      },
    );

    test(
      'workspaceRoot does not false-match an unrelated .git + pubspec.yaml directory',
      () async {
        final fakeDir = await Directory.systemTemp.createTemp(
          're2dart_fake_git_',
        );
        try {
          await Directory(p.join(fakeDir.path, '.git')).create();
          await File(p.join(fakeDir.path, 'pubspec.yaml')).writeAsString('''
name: unrelated_pkg
publish_to: none
environment:
  sdk: ^3.5.0
workspace:
  - other_pkg/
''');
          final helpersUri = Uri.file(
            p.join(
              E2eWorkspacePaths.e2ePackageDir,
              'test',
              'e2e',
              'e2e_helpers.dart',
            ),
          );
          final probePath = p.join(fakeDir.path, 'probe.dart');
          await File(probePath).writeAsString('''
import 'dart:io';
import '$helpersUri';

void main() {
  try {
    final root = E2eWorkspacePaths.workspaceRoot;
    stderr.writeln('FALSE_MATCH:\$root');
    exit(1);
  } on StateError {
    stdout.writeln('STATE_ERROR_OK');
  }
}
''');
          final env = Map<String, String>.of(Platform.environment)
            ..remove('RE2DART_WORKSPACE_ROOT');
          final res = await Process.run(
            Platform.resolvedExecutable,
            <String>[
              '--packages=${E2eWorkspacePaths.e2ePackageConfigPath}',
              'run',
              probePath,
            ],
            workingDirectory: fakeDir.path,
            environment: env,
            includeParentEnvironment: false,
          );
          expect(
            res.exitCode,
            equals(0),
            reason: 'stdout=${res.stdout} stderr=${res.stderr}',
          );
          expect((res.stdout as String).trim(), equals('STATE_ERROR_OK'));
        } finally {
          await fakeDir.delete(recursive: true);
        }
        expect(fakeDir.existsSync(), isFalse);
      },
    );

    test(
      'runDartScript resolves packages, supports extraFiles & scriptArgs, and cleans up temp dir',
      () async {
        final result = await E2eWorkspacePaths.runDartScript(
          '''
import 'dart:io';
import 'package:path/path.dart' as p;
import 'helper_lib.dart';

void main(List<String> args) {
  stdout.writeln(Directory.current.path);
  stdout.writeln(p.posix.join('a', greet(args.first)));
}
''',
          extraFiles: {
            'helper_lib.dart': "String greet(String name) => 'hi_\$name';",
          },
          scriptArgs: ['world'],
        );

        expect(result.succeeded, isTrue, reason: 'stderr: ${result.stderr}');
        final lines = result.stdout.trim().split('\n');
        expect(lines.length, equals(2));
        final tempDirPath = lines[0].trim();
        expect(lines[1].trim(), equals('a/hi_world'));
        // Verify temp directory was deleted in `finally`.
        expect(Directory(tempDirPath).existsSync(), isFalse);
      },
    );

    test(
      'runDartScript captures non-zero exitCode and stderr and still cleans up temp dir',
      () async {
        final result = await E2eWorkspacePaths.runDartScript('''
import 'dart:io';

void main() {
  stdout.writeln(Directory.current.path);
  stderr.writeln('intentional failure');
  exit(42);
}
''');

        expect(result.succeeded, isFalse);
        expect(result.exitCode, equals(42));
        expect(result.stderr, contains('intentional failure'));
        final tempDirPath = result.stdout.trim();
        expect(tempDirPath, isNotEmpty);
        expect(Directory(tempDirPath).existsSync(), isFalse);
      },
    );

    test('E2eProcessResult and E2eTempPackageResult getters and toString', () {
      const ok = E2eProcessResult(
        exitCode: 0,
        stdout: 'ok',
        stderr: '',
        generatedFiles: {'lib/a.g.dart': '// generated'},
      );
      const err = E2eProcessResult(exitCode: 1, stdout: '', stderr: 'boom');
      expect(ok.succeeded, isTrue);
      expect(err.succeeded, isFalse);
      expect(ok.toString(), contains('lib/a.g.dart'));

      const fullSuccess = E2eTempPackageResult(
        pubGetResult: ok,
        buildResult: ok,
        generatedFiles: {'lib/a.g.dart': '// gen'},
        runResult: ok,
      );
      const buildFailed = E2eTempPackageResult(
        pubGetResult: ok,
        buildResult: err,
        generatedFiles: {},
      );
      const runFailed = E2eTempPackageResult(
        pubGetResult: ok,
        buildResult: ok,
        generatedFiles: {'lib/a.g.dart': '// gen'},
        runResult: err,
      );
      expect(fullSuccess.succeeded, isTrue);
      expect(buildFailed.succeeded, isFalse);
      expect(runFailed.succeeded, isFalse);
      expect(fullSuccess.toString(), contains('pubGet: 0'));
    });

    test(
      'expectBase64DartTables accepts Base64 decodeScannerTable literals and rejects \\u escapes',
      () {
        const okCode = r'''
import 'package:re2dart/re2dart.dart';

final class Sample {
  static final _t = ScannerTable.equivalenceStride(
    asciiEc: decodeScannerTable('AQEB'),
  );
}
''';
        expectBase64DartTables(okCode);

        const badEscape = r'''
import 'package:re2dart/re2dart.dart';

final class Sample {
  static final _t = ScannerTable.equivalenceStride(
    asciiEc: decodeScannerTable('\u0041QEB'),
  );
}
''';
        expect(
          () => expectBase64DartTables(badEscape),
          throwsA(isA<TestFailure>()),
        );
      },
    );
  });
}
