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

import 'package:re2dart/compiler.dart';
import 'package:re2dart/re2dart.dart';
import 'package:source_span/source_span.dart';
import 'package:test/test.dart';

// ---------------------------------------------------------------------------
// Pure-Dart Graphviz DOT Grammar Validator
// ---------------------------------------------------------------------------

final class _DotNodeDecl {
  _DotNodeDecl(this.id, this.attrs);

  final String id;
  final Map<String, String> attrs;
}

final class _DotEdgeDecl {
  _DotEdgeDecl(this.from, this.to, this.attrs);

  final String from;
  final String to;
  final Map<String, String> attrs;
}

final class _ParsedDot {
  _ParsedDot({
    required this.graphName,
    required this.nodes,
    required this.edges,
  });

  final String graphName;
  final Map<String, _DotNodeDecl> nodes;
  final List<_DotEdgeDecl> edges;
}

void _assertNoUnsafeCodeUnits(String text, {required bool allowTab}) {
  for (var i = 0; i < text.length; i++) {
    final cu = text.codeUnitAt(i);
    if (cu == 0x0A) continue;
    if (cu == 0x09 && allowTab) continue;
    if (cu < 0x20 || cu == 0x7F) {
      fail('Forbidden raw control code unit 0x${cu.toRadixString(16)} at $i');
    }
    if ((cu >= 0x80 && cu <= 0x9F) || cu == 0x2028 || cu == 0x2029) {
      fail('Forbidden C1/line-sep code unit 0x${cu.toRadixString(16)} at $i');
    }
    if (cu >= 0xD800 && cu <= 0xDFFF) {
      if (cu <= 0xDBFF && i + 1 < text.length) {
        final next = text.codeUnitAt(i + 1);
        if (next >= 0xDC00 && next <= 0xDFFF) {
          i++;
          continue;
        }
      }
      fail('Forbidden lone surrogate 0x${cu.toRadixString(16)} at $i');
    }
  }
}

final class _DotParser {
  _DotParser(this.src);

  final String src;
  var _pos = 0;

  void _skipWs() {
    while (_pos < src.length) {
      final cu = src.codeUnitAt(_pos);
      if (cu == 0x20 || cu == 0x0A || cu == 0x09) {
        _pos++;
      } else {
        break;
      }
    }
  }

  bool _consumeLiteral(String lit) {
    _skipWs();
    if (src.startsWith(lit, _pos)) {
      _pos += lit.length;
      return true;
    }
    return false;
  }

  void _expectLiteral(String lit) {
    if (!_consumeLiteral(lit)) {
      fail(
        'Expected "$lit" at offset $_pos in DOT output:\n'
        '${src.substring(_pos, (_pos + 60).clamp(0, src.length))}',
      );
    }
  }

  String _readIdent() {
    _skipWs();
    final start = _pos;
    if (_pos >= src.length) {
      fail('Unexpected EOF reading DOT identifier at $_pos');
    }
    final first = src.codeUnitAt(_pos);
    final isFirstIdent =
        (first >= 0x41 && first <= 0x5A) ||
        (first >= 0x61 && first <= 0x7A) ||
        first == 0x5F;
    if (!isFirstIdent) {
      fail(
        'Expected DOT identifier at $_pos, found '
        '"${src.substring(_pos, (_pos + 20).clamp(0, src.length))}"',
      );
    }
    _pos++;
    while (_pos < src.length) {
      final cu = src.codeUnitAt(_pos);
      final isIdent =
          (cu >= 0x41 && cu <= 0x5A) ||
          (cu >= 0x61 && cu <= 0x7A) ||
          (cu >= 0x30 && cu <= 0x39) ||
          cu == 0x5F;
      if (!isIdent) break;
      _pos++;
    }
    return src.substring(start, _pos);
  }

  String _readQuotedString() {
    _skipWs();
    if (_pos >= src.length || src.codeUnitAt(_pos) != 0x22) {
      fail('Expected quoted string at $_pos');
    }
    _pos++; // consume opening '"'
    final rawStart = _pos;
    final decoded = StringBuffer();
    while (_pos < src.length) {
      final cu = src.codeUnitAt(_pos);
      if (cu == 0x0A) {
        fail('Unescaped newline inside DOT quoted string at $_pos');
      }
      if (cu == 0x22) {
        final rawContent = src.substring(rawStart, _pos);
        final utf8Len = utf8.encode(rawContent).length;
        expect(
          utf8Len,
          lessThanOrEqualTo(16384),
          reason:
              'DOT quoted string exceeds Graphviz 16384-byte limit ($utf8Len)',
        );
        _pos++; // consume closing '"'
        return decoded.toString();
      }
      if (cu == 0x5C) {
        _pos++;
        if (_pos >= src.length) {
          fail('Dangling backslash in DOT quoted string');
        }
        final esc = src.codeUnitAt(_pos);
        if (esc == 0x5C) {
          decoded.write(r'\');
        } else if (esc == 0x22) {
          decoded.write('"');
        } else if (esc == 0x6E) {
          // Intentional DOT label line break.
          decoded.write('\n');
        } else {
          fail(
            'Disallowed DOT escape "\\${String.fromCharCode(esc)}" at $_pos '
            '(risks Graphviz label substitution)',
          );
        }
        _pos++;
        continue;
      }
      decoded.writeCharCode(cu);
      _pos++;
    }
    fail('Unterminated DOT quoted string');
  }

  String _readAttrValue() {
    _skipWs();
    if (_pos < src.length && src.codeUnitAt(_pos) == 0x22) {
      return _readQuotedString();
    }
    return _readIdent();
  }

  Map<String, String> _readAttrList() {
    _expectLiteral('[');
    final attrs = <String, String>{};
    if (!_consumeLiteral(']')) {
      while (true) {
        final key = _readIdent();
        _expectLiteral('=');
        final val = _readAttrValue();
        expect(
          attrs.containsKey(key),
          isFalse,
          reason: 'Duplicate DOT attribute "$key"',
        );
        attrs[key] = val;
        if (_consumeLiteral(',')) {
          continue;
        }
        _expectLiteral(']');
        break;
      }
    }
    return attrs;
  }

  _ParsedDot parse() {
    final kw = _readIdent();
    expect(kw, 'digraph');
    final graphName = _readQuotedString();
    _expectLiteral('{');

    final nodes = <String, _DotNodeDecl>{};
    final edges = <_DotEdgeDecl>[];

    while (true) {
      _skipWs();
      if (_consumeLiteral('}')) {
        break;
      }
      final firstId = _readIdent();
      if (firstId == 'rankdir') {
        _expectLiteral('=');
        final dir = _readIdent();
        expect(dir, 'LR');
        _expectLiteral(';');
      } else if (firstId == 'node') {
        final attrs = _readAttrList();
        expect(attrs['shape'], 'circle');
        _expectLiteral(';');
      } else if (_consumeLiteral('->')) {
        final targetId = _readIdent();
        final attrs = _readAttrList();
        _expectLiteral(';');
        edges.add(_DotEdgeDecl(firstId, targetId, attrs));
      } else {
        final attrs = _readAttrList();
        _expectLiteral(';');
        expect(
          nodes.containsKey(firstId),
          isFalse,
          reason: 'Duplicate DOT node declaration "$firstId"',
        );
        nodes[firstId] = _DotNodeDecl(firstId, attrs);
      }
    }

    _skipWs();
    expect(_pos, src.length, reason: 'Trailing tokens after DOT closing "}"');
    return _ParsedDot(graphName: graphName, nodes: nodes, edges: edges);
  }
}

_ParsedDot _parseAndValidateDot(String dot, {ScannerIr? ir}) {
  expect(dot, endsWith('\n'));
  _assertNoUnsafeCodeUnits(dot, allowTab: false);

  final parsed = _DotParser(dot).parse();

  // Every edge endpoint must be declared.
  for (final e in parsed.edges) {
    expect(
      parsed.nodes.containsKey(e.from),
      isTrue,
      reason: 'Undeclared DOT edge source "${e.from}"',
    );
    expect(
      parsed.nodes.containsKey(e.to),
      isTrue,
      reason: 'Undeclared DOT edge target "${e.to}"',
    );
  }

  if (ir != null) {
    // Exact state nodes s0..s{N-1} and styling invariants.
    for (final s in ir.states) {
      final nodeId = 's${s.id}';
      final node = parsed.nodes[nodeId];
      expect(node, isNotNull, reason: 'Missing DOT node "$nodeId"');
      final isAccepting = s.acceptRule != null || s.eofAcceptRule != null;
      expect(node!.attrs['shape'], isAccepting ? 'doublecircle' : 'circle');
      expect(node.attrs['style'], s.saveMarker ? 'dashed' : isNull);
    }

    // Verify all 5 start contexts appear once on coalesced __start_<id> arrows.
    final startEdges = parsed.edges
        .where((e) => e.from.startsWith('__start_'))
        .toList();
    final seenContexts = <String, int>{};
    final seenStartTargets = <String>{};
    for (final e in startEdges) {
      expect(
        seenStartTargets.add(e.to),
        isTrue,
        reason: 'Duplicate DOT start arrow to ${e.to}',
      );
      expect(e.from, '__start_${e.to.substring(1)}');
      final startNode = parsed.nodes[e.from]!;
      expect(startNode.attrs['shape'], 'point');
      expect(startNode.attrs['label'], '');
      final targetId = int.parse(e.to.substring(1));
      for (final ctx in e.attrs['label']!.split(', ')) {
        expect(
          seenContexts.containsKey(ctx),
          isFalse,
          reason: 'Duplicate start context "$ctx"',
        );
        seenContexts[ctx] = targetId;
      }
    }
    expect(seenContexts, <String, int>{
      'startOfInput': ir.startStates.startOfInput,
      'afterLineTerminator': ir.startStates.afterLineTerminator,
      'afterWord': ir.startStates.afterWord,
      'afterLeadSurrogate': ir.startStates.afterLeadSurrogate,
      'afterNonWord': ir.startStates.afterNonWord,
    });

    // Dead lookahead box styling.
    for (final node in parsed.nodes.values) {
      if (node.id.contains('_dead_la_')) {
        expect(node.attrs['shape'], 'box');
        expect(node.attrs['style'], 'dashed');
        final incoming = parsed.edges.where((e) => e.to == node.id).toList();
        expect(incoming, hasLength(1));
        expect(incoming.single.attrs['style'], 'dashed');
      }
    }
  }

  return parsed;
}

// ---------------------------------------------------------------------------
// Pure-Dart Mermaid stateDiagram-v2 Grammar Validator
// ---------------------------------------------------------------------------

final class _MermaidEdge {
  _MermaidEdge(this.from, this.to, this.rawLabel);

  final String from;
  final String to;
  final String rawLabel;

  String get decodedLabel => decodeMermaidEntities(rawLabel);
}

final class _ParsedMermaid {
  _ParsedMermaid({required this.states, required this.edges});

  final Map<String, String> states;
  final List<_MermaidEdge> edges;

  String decodedState(String id) => decodeMermaidEntities(states[id]!);
}

const Set<int> _allowedMermaidEntityCodes = <int>{
  34,
  35,
  37,
  38,
  45,
  58,
  59,
  60,
  62,
  68,
  91,
  92,
  93,
  100,
  123,
  125,
};

final RegExp _mermaidStateLine = RegExp(r'^  state "([^"]*)" as (s[0-9]+)$');
final RegExp _mermaidEdgeLine = RegExp(
  r'^  (\[\*\]|s[0-9]+) --> (\[\*\]|s[0-9]+) : (.+)$',
);
final RegExp _mermaidEntityPattern = RegExp(r'#([0-9]+);');
final RegExp _strictDecimalEntityDigits = RegExp(r'^[1-9][0-9]*$');
final RegExp _mermaidDirectionHijack = RegExp(
  r'direction[\s\u00A0\u1680\u2000-\u200A\u2028\u2029\u202F\u205F\u3000\uFEFF]+(?:TB|BT|RL|LR)',
  caseSensitive: false,
);

String decodeMermaidEntities(String raw) => raw.replaceAllMapped(
  _mermaidEntityPattern,
  (m) => String.fromCharCode(int.parse(m.group(1)!)),
);

void _validateMermaidTextSafety(String raw, String context) {
  final stripped = StringBuffer();
  var i = 0;
  while (i < raw.length) {
    final cu = raw.codeUnitAt(i);
    if (cu == 0x23) {
      final semi = raw.indexOf(';', i + 1);
      if (semi == -1) {
        fail('Unescaped "#" without closing ";" in Mermaid $context: "$raw"');
      }
      final digits = raw.substring(i + 1, semi);
      if (!_strictDecimalEntityDigits.hasMatch(digits)) {
        fail(
          'Non-canonical Mermaid entity digits "#$digits;" in $context: "$raw"',
        );
      }
      final code = int.parse(digits);
      if (!_allowedMermaidEntityCodes.contains(code)) {
        fail('Disallowed Mermaid entity "#$digits;" in $context: "$raw"');
      }
      // Replace entity with safe placeholder (mirroring Mermaid encodeEntities).
      stripped.write('_');
      i = semi + 1;
      continue;
    }
    stripped.writeCharCode(cu);
    i++;
  }

  final plain = stripped.toString();
  for (final forbidden in const <String>[
    '"',
    ':',
    ';',
    '#',
    '%',
    '&',
    '<',
    '>',
    '{',
    '}',
    '[',
    ']',
    r'\',
    '--',
    '-->',
  ]) {
    expect(
      plain.contains(forbidden),
      isFalse,
      reason:
          'Forbidden unescaped "$forbidden" in Mermaid $context: "$raw" '
          '(placeholder form: "$plain")',
    );
  }
}

_ParsedMermaid _parseAndValidateMermaid(String mermaid, {ScannerIr? ir}) {
  expect(mermaid, endsWith('\n'));
  _assertNoUnsafeCodeUnits(mermaid, allowTab: false);
  expect(
    mermaid.contains('%%'),
    isFalse,
    reason: 'Raw "%%" triggers Mermaid cleanupComments stripping',
  );

  final lines = mermaid.split('\n');
  expect(lines.last, '');
  lines.removeLast();
  expect(lines, isNotEmpty);
  expect(lines.first, 'stateDiagram-v2');

  final states = <String, String>{};
  final edges = <_MermaidEdge>[];
  final seenStartTargets = <String>{};

  for (var idx = 1; idx < lines.length; idx++) {
    final line = lines[idx];
    expect(
      _mermaidDirectionHijack.hasMatch(line),
      isFalse,
      reason:
          'Line $idx triggers Mermaid stateDiagram.jison direction lexer '
          'hijack: "$line"',
    );
    final stateMatch = _mermaidStateLine.firstMatch(line);
    if (stateMatch != null) {
      final rawDesc = stateMatch.group(1)!;
      final stateId = stateMatch.group(2)!;
      expect(
        states.containsKey(stateId),
        isFalse,
        reason: 'Duplicate Mermaid state declaration "$stateId"',
      );
      _validateMermaidTextSafety(rawDesc, 'state $stateId');
      states[stateId] = rawDesc;
      continue;
    }

    final edgeMatch = _mermaidEdgeLine.firstMatch(line);
    if (edgeMatch != null) {
      final from = edgeMatch.group(1)!;
      final to = edgeMatch.group(2)!;
      final rawLabel = edgeMatch.group(3)!;
      expect(
        from == '[*]' && to == '[*]',
        isFalse,
        reason: 'Invalid "[*] --> [*]" transition on line $idx',
      );
      if (from == '[*]') {
        expect(
          seenStartTargets.add(to),
          isTrue,
          reason: 'Duplicate Mermaid start transition "[*] --> $to"',
        );
      }
      _validateMermaidTextSafety(rawLabel, 'edge $from --> $to');
      edges.add(_MermaidEdge(from, to, rawLabel));
      continue;
    }

    fail('Unrecognized Mermaid stateDiagram-v2 line $idx: "$line"');
  }

  for (final e in edges) {
    if (e.from != '[*]') {
      expect(
        states.containsKey(e.from),
        isTrue,
        reason: 'Undeclared Mermaid source state "${e.from}"',
      );
    }
    if (e.to != '[*]') {
      expect(
        states.containsKey(e.to),
        isTrue,
        reason: 'Undeclared Mermaid target state "${e.to}"',
      );
    }
  }

  if (ir != null) {
    expect(states.length, ir.states.length);
    for (var i = 0; i < ir.states.length; i++) {
      expect(states.containsKey('s$i'), isTrue);
    }

    final seenContexts = <String, int>{};
    for (final e in edges.where((e) => e.from == '[*]')) {
      final targetId = int.parse(e.to.substring(1));
      for (final ctx in e.decodedLabel.split(', ')) {
        expect(
          seenContexts.containsKey(ctx),
          isFalse,
          reason: 'Duplicate Mermaid start context "$ctx"',
        );
        seenContexts[ctx] = targetId;
      }
    }
    expect(seenContexts, <String, int>{
      'startOfInput': ir.startStates.startOfInput,
      'afterLineTerminator': ir.startStates.afterLineTerminator,
      'afterWord': ir.startStates.afterWord,
      'afterLeadSurrogate': ir.startStates.afterLeadSurrogate,
      'afterNonWord': ir.startStates.afterNonWord,
    });
  }

  return _ParsedMermaid(states: states, edges: edges);
}

// ---------------------------------------------------------------------------
// Synthetic Hand-Crafted IR Fixtures
// ---------------------------------------------------------------------------

ScannerIr _buildFullFeatureHandCraftedIr({
  required String rule0Name,
  required String rule1Name,
  required String rule2Name,
  bool unorderedTransitions = false,
  bool includePureDead = true,
  bool unicodeIgnoreCaseWordBoundary = false,
}) {
  // Alphabet with 6 classes covering [0, 0x10000):
  // class 1: 'a' (0x61..0x62)
  // class 2: 'b' (0x62..0x63) — adjacent to 'a' to test interval merging!
  // class 3: 'c' (0x63..0x64)
  // class 4: 'd' (0x64..0x65)
  // class 5: everything else
  final alphabet = IrAlphabet(
    classCount: 6,
    ranges: const <IrAlphabetRange>[
      IrAlphabetRange(start: 0, end: 0x61, classId: 5),
      IrAlphabetRange(start: 0x61, end: 0x62, classId: 1),
      IrAlphabetRange(start: 0x62, end: 0x63, classId: 2),
      IrAlphabetRange(start: 0x63, end: 0x64, classId: 3),
      IrAlphabetRange(start: 0x64, end: 0x65, classId: 4),
      IrAlphabetRange(start: 0x65, end: 0x10000, classId: 5),
    ],
  );

  final tagCommands = <List<IrTagOp>>[
    const <IrTagOp>[],
    const <IrTagOp>[
      IrTagOp.setPos(0),
      IrTagOp.setNeg(1),
      IrTagOp.copy(dst: 2, src: 0),
    ],
    const <IrTagOp>[IrTagOp.setPos(1)],
    const <IrTagOp>[IrTagOp.copy(dst: 0, src: 2)],
  ];

  // State 0: non-accepting start state with:
  // - class 1 & class 2 -> s1 with same tagCmd=1 (MUST coalesce to [ab])
  // - class 3 -> s1 with tagCmd=2 (MUST stay separate from [ab])
  // - class 4 -> s2 with live lookahead rule 1 (tagCmd=0, laTagCmd=3)
  // - class 5 -> pure dead (MUST be omitted) if includePureDead
  final s0Trans = <IrTransition>[
    const IrTransition(classId: 1, to: 1, tagCmd: 1),
    const IrTransition(classId: 2, to: 1, tagCmd: 1),
    const IrTransition(classId: 3, to: 1, tagCmd: 2),
    const IrTransition(
      classId: 4,
      to: 2,
      lookaheadAcceptRule: 1,
      lookaheadTagCmd: 3,
    ),
    if (includePureDead) const IrTransition(classId: 5, to: null),
  ];

  // State 3: non-accepting with 2 distinct dead lookahead arcs + EOF-only accept.
  final s3Trans = <IrTransition>[
    const IrTransition(
      classId: 1,
      to: null,
      lookaheadAcceptRule: 1,
      lookaheadTagCmd: 2,
    ),
    const IrTransition(classId: 2, to: null, lookaheadAcceptRule: 2),
    const IrTransition(classId: 3, to: null, lookaheadAcceptRule: 2),
  ];

  return ScannerIr(
    unicode: true,
    unicodeIgnoreCaseWordBoundary: unicodeIgnoreCaseWordBoundary,
    matchPolicy: MatchPolicy.longestMatch,
    alphabet: alphabet,
    registerCount: 3,
    needsMarker: true,
    rules: <IrRule>[
      IrRule(
        id: 0,
        name: rule0Name,
        matchEndReg: 2,
        captures: const <IrCapture>[
          IrCapture(group: 1, name: 'tok', startReg: 0, endReg: 1),
        ],
      ),
      IrRule(id: 1, name: rule1Name),
      IrRule(id: 2, name: rule2Name),
    ],
    startStates: const IrStartStates(
      startOfInput: 0,
      afterLineTerminator: 1,
      afterWord: 2,
      afterLeadSurrogate: 3,
      afterNonWord: 4,
    ),
    tagCommands: tagCommands,
    states: <IrState>[
      IrState(
        id: 0,
        transitions: unorderedTransitions ? s0Trans.reversed.toList() : s0Trans,
      ),
      // State 1: accepting + finalTagCmd + saveMarker.
      IrState(
        id: 1,
        acceptRule: 0,
        finalTagCmd: 2,
        eofAcceptRule: 0,
        eofTagCmd: 2,
        saveMarker: true,
        transitions: const <IrTransition>[IrTransition(classId: 1, to: 4)],
      ),
      // State 2: plain accepting (no saveMarker).
      IrState(id: 2, acceptRule: 1, eofAcceptRule: 1),
      // State 3: EOF-only accept with eofTagCmd + multiple dead LA arcs.
      IrState(
        id: 3,
        eofAcceptRule: 2,
        eofTagCmd: 3,
        transitions: unorderedTransitions ? s3Trans.reversed.toList() : s3Trans,
      ),
      // State 4: non-accepting sink state.
      IrState(id: 4),
    ],
  )..validate();
}

ScannerIr _build2000AlternatingRangesIr() {
  // 2,000 alternating ranges belonging to class 1 (even) and class 2 (odd).
  final ranges = <IrAlphabetRange>[];
  var start = 0;
  for (var i = 0; i < 4000; i++) {
    final end = i == 3999 ? 0x10000 : start + 8;
    ranges.add(
      IrAlphabetRange(start: start, end: end, classId: i.isEven ? 1 : 2),
    );
    start = end;
  }
  return ScannerIr(
    unicode: true,
    matchPolicy: MatchPolicy.longestMatch,
    alphabet: IrAlphabet(classCount: 3, ranges: ranges),
    registerCount: 0,
    needsMarker: false,
    rules: <IrRule>[IrRule(id: 0, name: 'manyRanges')],
    startStates: const IrStartStates.uniform(0),
    tagCommands: const <List<IrTagOp>>[<IrTagOp>[]],
    states: <IrState>[
      IrState(
        id: 0,
        transitions: const <IrTransition>[IrTransition(classId: 1, to: 1)],
      ),
      IrState(id: 1, acceptRule: 0, eofAcceptRule: 0),
    ],
  )..validate();
}

ScannerIr _buildManyTagOpsIr(int opCount) {
  assert(opCount >= 2);
  final ops = <IrTagOp>[
    for (var i = 0; i < opCount; i++)
      if (i == 0 || i % 3 == 0)
        IrTagOp.setPos(i)
      else if (i % 3 == 1)
        IrTagOp.setNeg(i)
      else
        IrTagOp.copy(dst: i, src: i - 1),
  ];
  final alphabet = IrAlphabet(
    classCount: 4,
    ranges: const <IrAlphabetRange>[
      IrAlphabetRange(start: 0, end: 0x61, classId: 3),
      IrAlphabetRange(start: 0x61, end: 0x62, classId: 1),
      IrAlphabetRange(start: 0x62, end: 0x63, classId: 2),
      IrAlphabetRange(start: 0x63, end: 0x10000, classId: 3),
    ],
  );
  return ScannerIr(
    unicode: true,
    matchPolicy: MatchPolicy.longestMatch,
    alphabet: alphabet,
    registerCount: opCount,
    needsMarker: true,
    rules: <IrRule>[
      IrRule(id: 0, name: 'manyFinal', matchEndReg: 0),
      IrRule(id: 1, name: 'manyEof'),
    ],
    startStates: const IrStartStates(
      startOfInput: 0,
      afterLineTerminator: 1,
      afterWord: 2,
      afterLeadSurrogate: 3,
      afterNonWord: 0,
    ),
    tagCommands: <List<IrTagOp>>[const <IrTagOp>[], ops],
    states: <IrState>[
      // State 0: live tagCmd and live lookaheadTagCmd + tagCmd.
      IrState(
        id: 0,
        transitions: const <IrTransition>[
          IrTransition(classId: 1, to: 1, tagCmd: 1),
          IrTransition(
            classId: 2,
            to: 3,
            tagCmd: 1,
            lookaheadAcceptRule: 1,
            lookaheadTagCmd: 1,
          ),
        ],
      ),
      // State 1: finalTagCmd (+ saveMarker).
      IrState(
        id: 1,
        acceptRule: 0,
        finalTagCmd: 1,
        eofAcceptRule: 0,
        eofTagCmd: 1,
        saveMarker: true,
      ),
      // State 2: EOF-only eofTagCmd.
      IrState(id: 2, eofAcceptRule: 1, eofTagCmd: 1),
      // State 3: dead lookaheadTagCmd.
      IrState(
        id: 3,
        transitions: const <IrTransition>[
          IrTransition(
            classId: 1,
            to: null,
            lookaheadAcceptRule: 0,
            lookaheadTagCmd: 1,
          ),
        ],
      ),
    ],
  )..validate();
}

ScannerIr _buildInvalidIr() => ScannerIr(
  unicode: true,
  matchPolicy: MatchPolicy.longestMatch,
  alphabet: IrAlphabet(
    classCount: 2,
    ranges: const <IrAlphabetRange>[
      IrAlphabetRange(start: 0, end: 0x10000, classId: 1),
    ],
  ),
  registerCount: 0,
  needsMarker: false,
  rules: const <IrRule>[],
  startStates: const IrStartStates.uniform(99), // Out of bounds!
  tagCommands: const <List<IrTagOp>>[<IrTagOp>[]],
  states: <IrState>[IrState(id: 0)],
);

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

void main() {
  group('package:re2dart/compiler.dart public API & co-import', () {
    test('RulePattern and RuleSpec const construction, equality, hashCode, '
        'exhaustive switch, and toString', () {
      const r1 = RulePattern.regexp(r'\d+');
      const r2 = RegexpRulePattern(r'\d+');
      const r3 = RulePattern.regexp(
        r'\d+',
        caseSensitive: false,
        multiLine: true,
        dotAll: true,
      );
      const s1 = RulePattern.string(r'\d+');
      const s2 = StringRulePattern(r'\d+');
      const s3 = RulePattern.string(r'\d+', caseSensitive: false);

      expect(r1, equals(r2));
      expect(r1.hashCode, equals(r2.hashCode));
      expect(r1.caseSensitive, isTrue);
      expect((r1 as RegexpRulePattern).multiLine, isFalse);
      expect(r1.dotAll, isFalse);
      expect(r1, isNot(equals(r3)));
      expect(r3.caseSensitive, isFalse);

      expect(s1, equals(s2));
      expect(s1.hashCode, equals(s2.hashCode));
      expect(s1.caseSensitive, isTrue);
      expect(s1, isNot(equals(s3)));
      expect(s3.caseSensitive, isFalse);

      // No cross-subtype equality between regexp and string with identical text.
      expect(r1, isNot(equals(s1)));
      expect(s1, isNot(equals(r1)));

      const spec1 = RuleSpec('num', r1);
      const spec2 = RuleSpec('num', r2);
      const spec3 = RuleSpec('other', r1);
      const spec4 = RuleSpec('num', s1);
      expect(spec1, equals(spec2));
      expect(spec1.hashCode, equals(spec2.hashCode));
      expect(spec1, isNot(equals(spec3)));
      expect(spec1, isNot(equals(spec4)));
      expect(spec1.toString(), contains('num'));
      expect(r1.toString(), contains('RegexpRulePattern'));
      expect(s1.toString(), contains('StringRulePattern'));

      String describePattern(RulePattern p) => switch (p) {
        RegexpRulePattern(:final pattern, :final multiLine, :final dotAll) =>
          're:$pattern:$multiLine:$dotAll',
        StringRulePattern(:final value, :final caseSensitive) =>
          'str:$value:$caseSensitive',
      };
      expect(describePattern(r3), r're:\d+:true:true');
      expect(describePattern(s3), r'str:\d+:false');
    });

    test('co-import with package:re2dart/re2dart.dart has zero conflicts and '
        'exposes full public surface', () {
      // Symbols from package:re2dart/re2dart.dart (authoring + lazy span).
      const cfg = ScannerConfig(
        mode: ScannerMode.code,
        codeStrategy: CodeStrategy.loopSwitch,
        tableLayout: TableLayout.auto,
      );
      const ruleAnnot = ScanRule(r'\d+');
      TableCompression acceptCompression(TableCompression c) => c;
      final lazyFile = createLazySourceFile('123');
      expect(cfg.mode, ScannerMode.code);
      expect(ruleAnnot.pattern, r'\d+');
      expect(
        acceptCompression(TableLayout.rowDisplacement),
        TableLayout.rowDisplacement,
      );
      expect(lazyFile.length, 3);

      // Public AST & range helpers from package:re2dart/compiler.dart.
      expect(maxBmpCodeUnit, 0x10000);
      expect(maxUnicodeCodePoint, 0x110000);
      final normalized = normalizeRanges(<CodePointRange>[
        const CodePointRange(0x61, 0x64),
        const CodePointRange(0x63, 0x66),
      ]);
      expect(normalized, <CodePointRange>[const CodePointRange(0x61, 0x66)]);
      expect(rangesContain(normalized, 0x62), isTrue);
      expect(
        unionRanges(normalized, <CodePointRange>[
          const CodePointRange(0x66, 0x68),
        ]),
        <CodePointRange>[const CodePointRange(0x61, 0x68)],
      );
      expect(
        intersectRanges(normalized, <CodePointRange>[
          const CodePointRange(0x62, 0x65),
        ]),
        <CodePointRange>[const CodePointRange(0x62, 0x65)],
      );
      expect(
        subtractRanges(normalized, <CodePointRange>[
          const CodePointRange(0x62, 0x65),
        ]),
        <CodePointRange>[
          const CodePointRange(0x61, 0x62),
          const CodePointRange(0x65, 0x66),
        ],
      );
      expect(complementRanges(normalized), isNotEmpty);

      // Exhaustive switch over RegexNode (10 subtypes) & CharClassItem (4 subtypes).
      String tagNode(RegexNode node) => switch (node) {
        EmptyNode() => 'empty',
        LiteralNode(:final codePoint) => 'lit:$codePoint',
        CharClassNode(:final items) =>
          'cc:${items.map((item) => switch (item) {
            CharClassLiteral(:final codePoint) => 'l:$codePoint',
            CharClassRange(:final from, :final to) => 'r:$from-$to',
            CharClassShorthand(:final kind) => 's:${kind.name}',
            CharClassUnicodeProperty(:final name) => 'p:$name',
          }).join(',')}',
        DotNode() => 'dot',
        SequenceNode(:final children) => 'seq(${children.length})',
        AlternationNode(:final alternatives) => 'alt(${alternatives.length})',
        QuantifierNode(:final min, :final max) => 'q($min..$max)',
        CaptureNode(:final index) => 'cap($index)',
        AssertionNode(:final kind) => 'assert(${kind.name})',
        LookaheadNode() => 'la',
      };

      expect(tagNode(parseStringLiteral('')), 'empty');
      expect(tagNode(parseStringLiteral('a')), 'lit:97');
      expect(
        tagNode(parseRegex(r'[a0-9\d\p{ASCII}]')),
        'cc:l:97,r:48-57,s:digit,p:ASCII',
      );
      expect(tagNode(parseRegex(r'.')), 'dot');
      expect(tagNode(parseRegex(r'ab')), 'seq(2)');
      expect(tagNode(parseRegex(r'a|b')), 'alt(2)');
      expect(tagNode(parseRegex(r'a+')), 'q(1..null)');
      expect(tagNode(parseRegex(r'(a)')), 'cap(1)');
      expect(tagNode(parseRegex(r'^')), 'assert(startOfInput)');
      expect(tagNode(parseRegex(r'(?=a)')), 'la');

      // Subset checker re-exports.
      final subRes = checkCaptureSubset(
        parseRegex(r'[0-9]+'),
        CaptureTargetType.intType,
      );
      expect(subRes, isA<SubsetCheckResult>());
      expect(subRes.isValid, isTrue);

      // IR & binding-spec re-exports (including IrAlphabetRange).
      const range = IrAlphabetRange(start: 0, end: 0x10000, classId: 1);
      expect(range.classId, 1);
      final binding = ScannerBindingSpec(
        className: 'TestScanner',
        generatedClassName: r'_$TestScanner',
        tokenType: 'String',
        isVoidScanner: false,
        rules: <RuleActionBinding>[
          RuleActionBinding(
            methodName: 'onInt',
            returnKind: RuleReturnKind.value,
            params: const <CaptureParamBinding>[
              CaptureParamBinding(
                paramName: 'v',
                captureGroup: 1,
                dartType: CaptureDartType.intType,
                isNullable: false,
                needsOverflowCheck: true,
              ),
            ],
          ),
        ],
      );
      expect(binding.rules.single.params.single.captureGroup, 1);
    });

    test(
      'pre-stage validation throws ScannerCompileException (never RangeError)',
      () {
        expect(
          () => compileScanner(const <RuleSpec>[]),
          throwsA(isA<ScannerCompileException>()),
        );
        const validRules = <RuleSpec>[RuleSpec('a', RulePattern.regexp('a'))];
        expect(
          () => compileScanner(validRules, maxRepeat: -1),
          throwsA(isA<ScannerCompileException>()),
        );
        expect(
          () => compileScanner(validRules, maxTnfaStates: 0),
          throwsA(isA<ScannerCompileException>()),
        );
        expect(
          () => compileScanner(validRules, maxTnfaStates: -5),
          throwsA(isA<ScannerCompileException>()),
        );
        expect(
          () => compileScanner(validRules, maxTdfaStates: 0),
          throwsA(isA<ScannerCompileException>()),
        );
        expect(
          () => compileScanner(validRules, maxTdfaStates: -1),
          throwsA(isA<ScannerCompileException>()),
        );

        // maxRepeat: 0 is valid for non-repeating patterns and {0}, rejects {1}.
        final zeroRepeat = compileScanner(
          const <RuleSpec>[RuleSpec('abc', RulePattern.regexp('abc'))],
          maxRepeat: 0,
        );
        expect(interpretScannerIr(zeroRepeat.toIr(), 'abc', 0)?.end, 3);
        expect(
          () => compileScanner(
            const <RuleSpec>[RuleSpec('r', RulePattern.regexp('a{1}'))],
            maxRepeat: 0,
          ),
          throwsA(isA<SourceSpanFormatException>()),
        );
      },
    );

    test('parseRegex SourceSpanFormatException propagates with exact span', () {
      try {
        compileScanner(const <RuleSpec>[
          RuleSpec('bad', RulePattern.regexp(r'abc(?!def)')),
        ]);
        fail('Expected SourceSpanFormatException');
      } on SourceSpanFormatException catch (e) {
        expect(e.span, isNotNull);
        expect(e.span!.start.offset, 3);
        expect(e.span!.text, '(?!');
      }
    });

    test('RulePattern.string handles metacharacters, empty, emoji, lone '
        'surrogates, and unicode vs legacy case folding', () {
      const metaLiteral = r'[a-z]+(foo)$^*?\';
      final metaCompiled = compileScanner(const <RuleSpec>[
        RuleSpec('meta', RulePattern.string(metaLiteral)),
      ]);
      final metaMatch = interpretScannerIr(metaCompiled.toIr(), metaLiteral, 0);
      expect(metaMatch, isNotNull);
      expect(metaMatch!.end, metaLiteral.length);
      expect(interpretScannerIr(metaCompiled.toIr(), 'afoo', 0), isNull);

      // Empty string literal rejected when allowEmptyMatch: false, allowed when true.
      expect(
        () => compileScanner(const <RuleSpec>[
          RuleSpec('emptyRule', RulePattern.string('')),
        ]),
        throwsA(
          isA<ScannerCompileException>().having(
            (e) => e.ruleName,
            'ruleName',
            'emptyRule',
          ),
        ),
      );
      final emptyAllowed = compileScanner(
        const <RuleSpec>[RuleSpec('emptyRule', RulePattern.string(''))],
        allowEmptyMatch: true,
      );
      final emptyMatch = interpretScannerIr(emptyAllowed.toIr(), 'xyz', 0);
      expect(emptyMatch?.start, 0);
      expect(emptyMatch?.end, 0);

      // Astral emoji under unicode: true and unicode: false.
      for (final u in const <bool>[true, false]) {
        final emojiCompiled = compileScanner(
          const <RuleSpec>[RuleSpec('emoji', RulePattern.string('😀'))],
          unicode: u,
        );
        final m = interpretScannerIr(emojiCompiled.toIr(), '😀!', 0);
        expect(m?.start, 0);
        expect(m?.end, 2);
      }

      // Lone lead surrogate under unicode: true matches lone lead, NOT pair lead.
      final loneLead = compileScanner(const <RuleSpec>[
        RuleSpec('lead', RulePattern.string('\uD83D')),
      ]);
      expect(interpretScannerIr(loneLead.toIr(), '\uD83Dx', 0)?.end, 1);
      expect(interpretScannerIr(loneLead.toIr(), '\uD83D\uDE00', 0), isNull);

      // Case-insensitive string literal: /iu folds k<->K and s<->ſ, legacy /i does not.
      final foldUnicode = compileScanner(const <RuleSpec>[
        RuleSpec('ks', RulePattern.string('ks', caseSensitive: false)),
      ]);
      expect(interpretScannerIr(foldUnicode.toIr(), '\u212A\u017F', 0)?.end, 2);
      expect(interpretScannerIr(foldUnicode.toIr(), 'KS', 0)?.end, 2);

      final foldLegacy = compileScanner(
        const <RuleSpec>[
          RuleSpec('ks', RulePattern.string('ks', caseSensitive: false)),
        ],
        unicode: false,
      );
      expect(interpretScannerIr(foldLegacy.toIr(), 'KS', 0)?.end, 2);
      expect(interpretScannerIr(foldLegacy.toIr(), '\u212A\u017F', 0), isNull);
    });

    test('arbitrary rule names (empty, duplicate, punctuated) compile and '
        'emit valid JSON, DOT, and Mermaid', () {
      final compiled = compileScanner(const <RuleSpec>[
        RuleSpec('', RulePattern.regexp(r'[0-9]+')),
        RuleSpec('dup', RulePattern.regexp(r'[a-z]+')),
        RuleSpec('dup', RulePattern.string('==')),
        RuleSpec('weird "a\\b"\n%%:;[{}]-->', RulePattern.string('::')),
      ]);
      final ir = compiled.toIr();
      expect(ir.rules.map((r) => r.name).toList(), <String>[
        '',
        'dup',
        'dup',
        'weird "a\\b"\n%%:;[{}]-->',
      ]);

      final decoded = ScannerIr.fromJson(
        jsonDecode(compiled.toJson()) as Map<String, Object?>,
      );
      expect(decoded, equals(ir));
      _parseAndValidateDot(compiled.toDot(), ir: ir);
      _parseAndValidateMermaid(compiled.toMermaid(), ir: ir);
    });

    test('all 4 (minimize, allocateRegisters) modes produce identical matches '
        'and nonNullCaptureGroups', () {
      const rules = <RuleSpec>[
        RuleSpec('pair', RulePattern.regexp(r'(?<k>[a-z]+)(?:=(?<v>[0-9]+))?')),
        RuleSpec('la', RulePattern.regexp(r'([0-9]+)(?=(?:px|em))')),
        RuleSpec('ws', RulePattern.regexp(r'[ \t]+')),
      ];
      final results = <CompiledScanner>[
        for (final minimize in const <bool>[false, true])
          for (final alloc in const <bool>[false, true])
            compileScanner(
              rules,
              minimize: minimize,
              allocateRegisters: alloc,
            ),
      ];

      final baseline = results.first;
      expect(baseline.nonNullCaptureGroups(0), <int>{1});
      expect(baseline.nonNullCaptureGroups(1), <int>{1});
      expect(baseline.nonNullCaptureGroups(2), isEmpty);

      const probes = <String>['foo=42', 'bar', '12px', '12em', '12', '  \t'];
      for (final other in results.skip(1)) {
        for (var r = 0; r < rules.length; r++) {
          expect(
            other.nonNullCaptureGroups(r),
            baseline.nonNullCaptureGroups(r),
          );
        }
        for (final input in probes) {
          for (var pos = 0; pos <= input.length; pos++) {
            expect(
              interpretScannerIr(other.toIr(), input, pos),
              interpretScannerIr(baseline.toIr(), input, pos),
            );
          }
        }
      }
    });

    test('CompiledScanner immutability, defensive snapshot, bounds, and '
        'shadowing diagnostics', () {
      final mutableRules = <RuleSpec>[
        const RuleSpec('num', RulePattern.regexp(r'([0-9]+)(?:\.([0-9]+))?')),
        const RuleSpec('id', RulePattern.regexp(r'[a-z]+')),
      ];
      final compiled = compileScanner(mutableRules);

      // Mutating caller's input list does not affect compiled.rules.
      mutableRules.clear();
      expect(compiled.rules, hasLength(2));
      expect(compiled.parsedRules, hasLength(2));
      expect(compiled.unicode, isTrue);
      expect(compiled.matchPolicy, MatchPolicy.longestMatch);

      // Returned views are unmodifiable.
      expect(
        () => compiled.rules.add(const RuleSpec('x', RulePattern.string('x'))),
        throwsUnsupportedError,
      );
      expect(
        compiled.parsedRules.clear,
        throwsUnsupportedError,
      );
      expect(
        () => compiled.nonNullCaptureGroups(0).add(99),
        throwsUnsupportedError,
      );
      expect(compiled.nonNullCaptureGroups(0), <int>{1});
      expect(compiled.nonNullCaptureGroups(1), isEmpty);

      // RangeError bounds on nonNullCaptureGroups.
      expect(() => compiled.nonNullCaptureGroups(-1), throwsRangeError);
      expect(() => compiled.nonNullCaptureGroups(2), throwsRangeError);

      // toIr() returns identical immutable instance.
      expect(identical(compiled.toIr(), compiled.toIr()), isTrue);

      // Shadowing check enforced when checkShadowing: true, relaxed when false.
      const shadowed = <RuleSpec>[
        RuleSpec('word', RulePattern.regexp(r'[a-z]+')),
        RuleSpec('ifKw', RulePattern.string('if')),
      ];
      expect(
        () => compileScanner(shadowed),
        throwsA(
          isA<ScannerCompileException>().having(
            (e) => e.ruleName,
            'ruleName',
            'ifKw',
          ),
        ),
      );
      final unshadowed = compileScanner(shadowed, checkShadowing: false);
      expect(unshadowed.rules, hasLength(2));
    });
  });

  group('JSON emitter (emitJson & CompiledScanner.toJson)', () {
    test('pretty vs compact formatting matches JsonEncoder contract', () {
      final compiled = compileScanner(const <RuleSpec>[
        RuleSpec('number', RulePattern.regexp(r'(\d+)')),
        RuleSpec('ws', RulePattern.regexp(r'[ \t\r\n]+')),
      ]);
      final ir = compiled.toIr();

      final pretty = compiled.toJson();
      final compact = compiled.toJson(pretty: false);

      expect(pretty, emitJson(ir));
      expect(compact, emitJson(ir, pretty: false));
      expect(pretty, const JsonEncoder.withIndent('  ').convert(ir.toJson()));
      expect(compact, jsonEncode(ir.toJson()));
      expect(pretty, contains('\n  "format": "re2dart-ir",'));
      expect(compact.contains('\n'), isFalse);

      final decodedPretty = ScannerIr.fromJson(
        jsonDecode(pretty) as Map<String, Object?>,
      );
      final decodedCompact = ScannerIr.fromJson(
        jsonDecode(compact) as Map<String, Object?>,
      );
      expect(decodedPretty, equals(ir));
      expect(decodedCompact, equals(ir));
    });

    test('lossless JSON round-trip and behavioral parity across features', () {
      final fixtures = <ScannerIr>[
        // Multi-rule lexer with captures & trailing lookahead.
        compileScanner(const <RuleSpec>[
          RuleSpec('kw', RulePattern.string('return')),
          RuleSpec('call', RulePattern.regexp(r'(?<fn>[a-z]+)(?=\s*\()')),
          RuleSpec(
            'num',
            RulePattern.regexp(r'(?<int>\d+)(?:\.(?<frac>\d+))?'),
          ),
          RuleSpec('id', RulePattern.regexp(r'[a-z_][a-z0-9_]*')),
          RuleSpec('ws', RulePattern.regexp(r'[ \t\r\n]+')),
        ]).toIr(),
        // Multi-line ^/$ + word boundaries -> 5 start contexts, EOF, LA.
        compileScanner(
          const <RuleSpec>[
            RuleSpec(
              'bolWord',
              RulePattern.regexp(r'^\b\w+\b$', multiLine: true),
            ),
          ],
          matchPolicy: MatchPolicy.leftmostFirst,
          allowEmptyMatch: true,
        ).toIr(),
        // unicodeIgnoreCaseWordBoundary: true.
        compileScanner(
          const <RuleSpec>[
            RuleSpec(
              'iuBoundary',
              RulePattern.regexp(r'\b[a-z]+\b', caseSensitive: false),
            ),
          ],
        ).toIr(),
        // Hand-crafted 5-start-state IR with pathological names.
        _buildFullFeatureHandCraftedIr(
          rule0Name: 'quote"slash\\nl\n',
          rule1Name: 'emoji😀lead\uD800trail\uDC00',
          rule2Name: '',
          unicodeIgnoreCaseWordBoundary: true,
        ),
        // Minimal 0-rule IR.
        ScannerIr(
          unicode: false,
          matchPolicy: MatchPolicy.leftmostFirst,
          alphabet: IrAlphabet(
            classCount: 2,
            ranges: const <IrAlphabetRange>[
              IrAlphabetRange(start: 0, end: 0x10000, classId: 1),
            ],
          ),
          registerCount: 0,
          needsMarker: false,
          rules: const <IrRule>[],
          startStates: const IrStartStates.uniform(0),
          tagCommands: const <List<IrTagOp>>[<IrTagOp>[]],
          states: <IrState>[IrState(id: 0)],
        ),
      ];

      for (final ir in fixtures) {
        final p1 = emitJson(ir);
        final p2 = emitJson(ir);
        final c1 = emitJson(ir, pretty: false);
        expect(p1, equals(p2), reason: 'emitJson must be deterministic');
        expect(c1.contains('\n'), isFalse);

        // Verify unicodeIgnoreCaseWordBoundary wire omission when false.
        final map = jsonDecode(c1) as Map<String, Object?>;
        if (ir.unicodeIgnoreCaseWordBoundary) {
          expect(map['unicodeIgnoreCaseWordBoundary'], isTrue);
        } else {
          expect(map.containsKey('unicodeIgnoreCaseWordBoundary'), isFalse);
        }

        final decoded = ScannerIr.fromJson(map);
        expect(decoded, equals(ir));

        const probes = <String>[
          '',
          'return foo(12.34)',
          'hello\nworld',
          'ſKsK',
          'abcd',
        ];
        for (final input in probes) {
          for (var pos = 0; pos <= input.length; pos++) {
            expect(
              interpretScannerIr(decoded, input, pos),
              interpretScannerIr(ir, input, pos),
            );
          }
        }
      }
    });

    test('throws FormatException on invalid ScannerIr', () {
      final bad = _buildInvalidIr();
      expect(() => emitJson(bad), throwsFormatException);
      expect(() => emitJson(bad, pretty: false), throwsFormatException);
    });
  });

  group('Graphviz DOT emitter (emitDot & CompiledScanner.toDot)', () {
    test('pathological graphNames are safely quoted and escaped', () {
      final compiled = compileScanner(const <RuleSpec>[
        RuleSpec('id', RulePattern.regexp(r'[a-z]+')),
      ]);
      final ir = compiled.toIr();

      const graphNames = <String>[
        're2dart',
        '',
        'digraph',
        'node',
        'edge',
        'strict',
        'subgraph',
        '123 leading digits & spaces',
        r'a"b\c',
        r'trailing_backslash\',
        'ctrl\n\r\t\x00\x7F',
        r'subst\N\G\E\T\H\L\l\r',
        'lineSep\u2028\u2029c1\u0085',
        'emoji😀pair',
        'loneLead\uD800andTrail\uDC00',
      ];

      for (final name in graphNames) {
        final dot = compiled.toDot(graphName: name);
        expect(dot, emitDot(ir, graphName: name));
        final parsed = _parseAndValidateDot(dot, ir: ir);
        expect(parsed.graphName, isNotNull);
        expect(dot.split('\n').first, startsWith('digraph "'));
      }
    });

    test('parallel edge coalescing, pure-dead omission, and transition-order '
        'determinism', () {
      final ordered = _buildFullFeatureHandCraftedIr(
        rule0Name: 'tok',
        rule1Name: 'la1',
        rule2Name: 'la2',
      );
      final unordered = _buildFullFeatureHandCraftedIr(
        rule0Name: 'tok',
        rule1Name: 'la1',
        rule2Name: 'la2',
        unorderedTransitions: true,
      );
      final withoutDead = _buildFullFeatureHandCraftedIr(
        rule0Name: 'tok',
        rule1Name: 'la1',
        rule2Name: 'la2',
        includePureDead: false,
      );

      final dotOrdered = emitDot(ordered);
      final dotUnordered = emitDot(unordered);
      final dotWithoutDead = emitDot(withoutDead);

      // Transition order & pure-dead transitions must not alter DOT output.
      expect(dotOrdered, equals(dotUnordered));
      expect(dotOrdered, equals(dotWithoutDead));

      final parsed = _parseAndValidateDot(dotOrdered, ir: ordered);

      // s0 -> s1 edges: classes 1 ('a') and 2 ('b') merged into [ab] with tagCmd=1,
      // while class 3 ('c') stays separate with tagCmd=2.
      final s0ToS1 = parsed.edges
          .where((e) => e.from == 's0' && e.to == 's1')
          .toList();
      expect(s0ToS1, hasLength(2));
      expect(s0ToS1[0].attrs['label'], '[ab] / r0=pos, r1=-1, r2=r0');
      expect(s0ToS1[1].attrs['label'], '[c] / r1=pos');

      // s0 -> s2 live lookahead edge.
      final s0ToS2 = parsed.edges
          .where((e) => e.from == 's0' && e.to == 's2')
          .single;
      expect(s0ToS2.attrs['label'], '[d] / LA #1: la1 (r0=r2)');

      // s1 accepting + finalTagCmd + matchEndReg + saveMarker.
      final s1 = parsed.nodes['s1']!;
      expect(s1.attrs['shape'], 'doublecircle');
      expect(s1.attrs['style'], 'dashed');
      expect(
        s1.attrs['label'],
        's1\n#0: tok [end=r2]\nfinal: r1=pos\n[saveMarker]',
      );

      // s3 EOF-only accept + eofTagCmd + 2 dead lookahead dashed boxes.
      final s3 = parsed.nodes['s3']!;
      expect(s3.attrs['shape'], 'doublecircle');
      expect(s3.attrs['style'], isNull);
      expect(s3.attrs['label'], 's3\nEOF #2: la2\neofTag: r0=r2');

      final deadBox0 = parsed.nodes['s3_dead_la_0']!;
      final deadBox1 = parsed.nodes['s3_dead_la_1']!;
      expect(deadBox0.attrs['label'], 'LA #1: la1\nr1=pos');
      expect(deadBox1.attrs['label'], 'LA #2: la2');
      final s3DeadEdges = parsed.edges
          .where((e) => e.from == 's3' && e.to.startsWith('s3_dead_la_'))
          .toList();
      expect(s3DeadEdges, hasLength(2));
      expect(s3DeadEdges[0].attrs['label'], '[a]');
      expect(s3DeadEdges[1].attrs['label'], '[bc]');
    });

    test(
      'complement shorthand and >12-range truncation keep DOT under 16KB',
      () {
        // Complement shorthand cases.
        final negA = compileScanner(const <RuleSpec>[
          RuleSpec('notA', RulePattern.regexp(r'[^a]+')),
        ]);
        final negADot = negA.toDot();
        final parsedNegA = _parseAndValidateDot(negADot, ir: negA.toIr());
        expect(
          parsedNegA.edges.any((e) => (e.attrs['label'] ?? '').contains('[^a')),
          isTrue,
        );

        final dotAll = compileScanner(const <RuleSpec>[
          RuleSpec('any', RulePattern.regexp(r'.+', dotAll: true)),
        ]);
        _parseAndValidateDot(dotAll.toDot(), ir: dotAll.toIr());

        final nonDigit = compileScanner(const <RuleSpec>[
          RuleSpec('nonDigit', RulePattern.regexp(r'\D+')),
        ]);
        final parsedNonDigit = _parseAndValidateDot(
          nonDigit.toDot(),
          ir: nonDigit.toIr(),
        );
        expect(
          parsedNonDigit.edges.any(
            (e) => (e.attrs['label'] ?? '').contains('[^0-9'),
          ),
          isTrue,
        );

        // High-range Unicode property \p{L}+.
        final unicodeLetters = compileScanner(const <RuleSpec>[
          RuleSpec('letters', RulePattern.regexp(r'\p{L}+')),
        ]);
        final lettersDot = unicodeLetters.toDot();
        _parseAndValidateDot(lettersDot, ir: unicodeLetters.toIr());
        expect(lettersDot, contains('... (+'));

        // Synthetic 2,000-alternating-range alphabet.
        final manyIr = _build2000AlternatingRangesIr();
        final manyDot = emitDot(manyIr);
        final parsedMany = _parseAndValidateDot(manyDot, ir: manyIr);
        final edgeLabel = parsedMany.edges
            .where((e) => e.from == 's0' && e.to == 's1')
            .single
            .attrs['label']!;
        expect(edgeLabel, contains('... (+1992 ranges)]'));
      },
    );

    test('full-alphabet [0, 0x10000) edge under unicode: false formats '
        r'[\x00-\uFFFF] in DOT and Mermaid', () {
      for (final pattern in const <RulePattern>[
        RulePattern.regexp(r'.+', dotAll: true),
        RulePattern.regexp(r'[^]+'),
      ]) {
        final compiled = compileScanner(<RuleSpec>[
          RuleSpec('any', pattern),
        ], unicode: false);
        final ir = compiled.toIr();

        final dot = compiled.toDot();
        expect(dot, contains(r'[\\x00-\\uFFFF]'));
        final parsedDot = _parseAndValidateDot(dot, ir: ir);
        expect(
          parsedDot.edges.any((e) => e.attrs['label'] == r'[\x00-\uFFFF]'),
          isTrue,
        );

        final mermaid = compiled.toMermaid();
        expect(mermaid, contains('#91;#92;x00-#92;uFFFF#93;'));
        final parsedMermaid = _parseAndValidateMermaid(mermaid, ir: ir);
        expect(
          parsedMermaid.edges.any((e) => e.decodedLabel == r'[\x00-\uFFFF]'),
          isTrue,
        );
      }
    });

    test('transition-level lookaheadAcceptRule appends [end=rN] consistently '
        'in DOT and Mermaid', () {
      final alphabet = IrAlphabet(
        classCount: 5,
        ranges: const <IrAlphabetRange>[
          IrAlphabetRange(start: 0, end: 0x61, classId: 4),
          IrAlphabetRange(start: 0x61, end: 0x62, classId: 1),
          IrAlphabetRange(start: 0x62, end: 0x63, classId: 2),
          IrAlphabetRange(start: 0x63, end: 0x64, classId: 3),
          IrAlphabetRange(start: 0x64, end: 0x10000, classId: 4),
        ],
      );
      final ir = ScannerIr(
        unicode: true,
        matchPolicy: MatchPolicy.longestMatch,
        alphabet: alphabet,
        registerCount: 3,
        needsMarker: false,
        rules: <IrRule>[IrRule(id: 0, name: 'laWithEnd', matchEndReg: 2)],
        startStates: const IrStartStates.uniform(0),
        tagCommands: const <List<IrTagOp>>[
          <IrTagOp>[],
          <IrTagOp>[IrTagOp.copy(dst: 0, src: 2)],
        ],
        states: <IrState>[
          IrState(
            id: 0,
            transitions: const <IrTransition>[
              // Live LA with lookaheadTagCmd.
              IrTransition(
                classId: 1,
                to: 1,
                lookaheadAcceptRule: 0,
                lookaheadTagCmd: 1,
              ),
              // Live LA without lookaheadTagCmd.
              IrTransition(classId: 2, to: 1, lookaheadAcceptRule: 0),
              // Dead LA with lookaheadTagCmd.
              IrTransition(
                classId: 3,
                to: null,
                lookaheadAcceptRule: 0,
                lookaheadTagCmd: 1,
              ),
              // Dead LA without lookaheadTagCmd.
              IrTransition(classId: 4, to: null, lookaheadAcceptRule: 0),
            ],
          ),
          IrState(id: 1, acceptRule: 0, eofAcceptRule: 0),
        ],
      )..validate();

      final parsedDot = _parseAndValidateDot(emitDot(ir), ir: ir);
      final s0ToS1Dot = parsedDot.edges
          .where((e) => e.from == 's0' && e.to == 's1')
          .toList();
      expect(s0ToS1Dot, hasLength(2));
      expect(
        s0ToS1Dot[0].attrs['label'],
        '[a] / LA #0: laWithEnd [end=r2] (r0=r2)',
      );
      expect(s0ToS1Dot[1].attrs['label'], '[b] / LA #0: laWithEnd [end=r2]');
      // Dead LA edges sort by smallest code unit ascending:
      // class 4 ([^a-c], starts at 0x00) precedes class 3 ([c], starts at 0x63).
      expect(
        parsedDot.nodes['s0_dead_la_0']!.attrs['label'],
        'LA #0: laWithEnd [end=r2]',
      );
      expect(
        parsedDot.nodes['s0_dead_la_1']!.attrs['label'],
        'LA #0: laWithEnd [end=r2]\nr0=r2',
      );

      final parsedMmd = _parseAndValidateMermaid(emitMermaid(ir), ir: ir);
      final s0ToS1Mmd = parsedMmd.edges
          .where((e) => e.from == 's0' && e.to == 's1')
          .toList();
      expect(s0ToS1Mmd, hasLength(2));
      expect(
        s0ToS1Mmd[0].decodedLabel,
        '[a] / LA #0: laWithEnd [end=r2] (r0=r2)',
      );
      expect(s0ToS1Mmd[1].decodedLabel, '[b] / LA #0: laWithEnd [end=r2]');
      final s0DeadMmd = parsedMmd.edges
          .where((e) => e.from == 's0' && e.to == '[*]')
          .toList();
      expect(s0DeadMmd, hasLength(2));
      expect(
        s0DeadMmd[0].decodedLabel,
        '[^a-c] / LA #0: laWithEnd [end=r2]',
      );
      expect(
        s0DeadMmd[1].decodedLabel,
        '[c] / LA #0: laWithEnd [end=r2] (r0=r2)',
      );

      // Compiled trailing lookahead a(?=b) and boundary-triggered a(?=b\b).
      final simpleLa = compileScanner(const <RuleSpec>[
        RuleSpec('aBeforeB', RulePattern.regexp(r'a(?=b)')),
      ]);
      final simpleIr = simpleLa.toIr();
      final simpleReg = simpleIr.rules.single.matchEndReg;
      expect(simpleReg, isNotNull);
      final simpleDot = _parseAndValidateDot(simpleLa.toDot(), ir: simpleIr);
      expect(
        simpleDot.nodes.values.any(
          (n) => (n.attrs['label'] ?? '').contains(
            '#0: aBeforeB [end=r$simpleReg]',
          ),
        ),
        isTrue,
      );
      final simpleMmd = _parseAndValidateMermaid(
        simpleLa.toMermaid(),
        ir: simpleIr,
      );
      expect(
        simpleMmd.states.keys.any(
          (id) => simpleMmd
              .decodedState(id)
              .contains('#0: aBeforeB [end=r$simpleReg]'),
        ),
        isTrue,
      );

      final edgeLa = compileScanner(const <RuleSpec>[
        RuleSpec('aBeforeBWord', RulePattern.regexp(r'a(?=b\b)')),
        RuleSpec('abx', RulePattern.string('abx')),
      ]);
      final edgeLaIr = edgeLa.toIr();
      final edgeLaReg = edgeLaIr.rules[0].matchEndReg;
      expect(edgeLaReg, isNotNull);
      final edgeLaDot = _parseAndValidateDot(edgeLa.toDot(), ir: edgeLaIr);
      final hasDotEdgeLaEnd =
          edgeLaDot.edges.any(
            (e) => (e.attrs['label'] ?? '').contains(
              'LA #0: aBeforeBWord [end=r$edgeLaReg]',
            ),
          ) ||
          edgeLaDot.nodes.values.any(
            (n) =>
                n.id.contains('_dead_la_') &&
                (n.attrs['label'] ?? '').contains(
                  'LA #0: aBeforeBWord [end=r$edgeLaReg]',
                ),
          );
      expect(hasDotEdgeLaEnd, isTrue);
      final edgeLaMmd = _parseAndValidateMermaid(
        edgeLa.toMermaid(),
        ir: edgeLaIr,
      );
      expect(
        edgeLaMmd.edges.any(
          (e) => e.decodedLabel.contains(
            'LA #0: aBeforeBWord [end=r$edgeLaReg]',
          ),
        ),
        isTrue,
      );
    });

    test('_formatTagCmd truncates >12 ops across all 5 tag sites to stay '
        'under Graphviz 16,384-byte limit (DOT and Mermaid)', () {
      // Exact boundary: 12 ops -> untruncated.
      final ir12 = _buildManyTagOpsIr(12);
      final dot12 = emitDot(ir12);
      final mmd12 = emitMermaid(ir12);
      final parsedDot12 = _parseAndValidateDot(dot12, ir: ir12);
      final parsedMmd12 = _parseAndValidateMermaid(mmd12, ir: ir12);
      expect(dot12, isNot(contains('... (+')));
      expect(mmd12, isNot(contains('... (+')));
      const expected12 =
          'r0=pos, r1=-1, r2=r1, r3=pos, r4=-1, r5=r4, '
          'r6=pos, r7=-1, r8=r7, r9=pos, r10=-1, r11=r10';
      expect(parsedDot12.nodes['s1']!.attrs['label'], contains(expected12));
      expect(parsedDot12.nodes['s2']!.attrs['label'], contains(expected12));
      expect(
        parsedDot12.nodes['s3_dead_la_0']!.attrs['label'],
        contains(expected12),
      );
      expect(parsedMmd12.decodedState('s1'), contains(expected12));
      expect(parsedMmd12.decodedState('s2'), contains(expected12));

      // Exact boundary: 13 ops -> first 8 ops + ", ... (+5 ops)" at all 5 sites.
      final ir13 = _buildManyTagOpsIr(13);
      const expected13 =
          'r0=pos, r1=-1, r2=r1, r3=pos, r4=-1, r5=r4, '
          'r6=pos, r7=-1, ... (+5 ops)';
      final parsedDot13 = _parseAndValidateDot(emitDot(ir13), ir: ir13);
      final parsedMmd13 = _parseAndValidateMermaid(emitMermaid(ir13), ir: ir13);
      expect(
        parsedDot13.nodes['s1']!.attrs['label'],
        contains('final: $expected13'),
      );
      expect(
        parsedDot13.nodes['s2']!.attrs['label'],
        contains('eofTag: $expected13'),
      );
      expect(
        parsedDot13.edges
            .where((e) => e.from == 's0' && e.to == 's1')
            .single
            .attrs['label'],
        '[a] / $expected13',
      );
      expect(
        parsedDot13.edges
            .where((e) => e.from == 's0' && e.to == 's3')
            .single
            .attrs['label'],
        '[b] / LA #1: manyEof ($expected13) / $expected13',
      );
      expect(
        parsedDot13.nodes['s3_dead_la_0']!.attrs['label'],
        'LA #0: manyFinal [end=r0]\n$expected13',
      );
      expect(parsedMmd13.decodedState('s1'), contains('final: $expected13'));
      expect(parsedMmd13.decodedState('s2'), contains('eofTag: $expected13'));
      expect(
        parsedMmd13.edges
            .where((e) => e.from == 's0' && e.to == 's1')
            .single
            .decodedLabel,
        '[a] / $expected13',
      );
      expect(
        parsedMmd13.edges
            .where((e) => e.from == 's0' && e.to == 's3')
            .single
            .decodedLabel,
        '[b] / LA #1: manyEof ($expected13) / $expected13',
      );
      expect(
        parsedMmd13.edges
            .where((e) => e.from == 's3' && e.to == '[*]')
            .single
            .decodedLabel,
        '[a] / LA #0: manyFinal [end=r0] ($expected13)',
      );

      // 2,000 ops across all 5 sites -> every DOT quoted string <= 16384 bytes.
      final ir2000 = _buildManyTagOpsIr(2000);
      const expected2000 =
          'r0=pos, r1=-1, r2=r1, r3=pos, r4=-1, r5=r4, '
          'r6=pos, r7=-1, ... (+1992 ops)';
      final dot2000 = emitDot(ir2000);
      final mmd2000 = emitMermaid(ir2000);
      final parsedDot2000 = _parseAndValidateDot(dot2000, ir: ir2000);
      final parsedMmd2000 = _parseAndValidateMermaid(mmd2000, ir: ir2000);
      expect(
        parsedDot2000.nodes['s1']!.attrs['label'],
        contains('final: $expected2000'),
      );
      expect(
        parsedDot2000.nodes['s2']!.attrs['label'],
        contains('eofTag: $expected2000'),
      );
      expect(
        parsedDot2000.edges
            .where((e) => e.from == 's0' && e.to == 's1')
            .single
            .attrs['label'],
        '[a] / $expected2000',
      );
      expect(
        parsedDot2000.edges
            .where((e) => e.from == 's0' && e.to == 's3')
            .single
            .attrs['label'],
        '[b] / LA #1: manyEof ($expected2000) / $expected2000',
      );
      expect(
        parsedDot2000.nodes['s3_dead_la_0']!.attrs['label'],
        'LA #0: manyFinal [end=r0]\n$expected2000',
      );
      expect(
        parsedMmd2000.decodedState('s1'),
        contains('final: $expected2000'),
      );
      expect(
        parsedMmd2000.decodedState('s2'),
        contains('eofTag: $expected2000'),
      );
      expect(
        parsedMmd2000.edges
            .where((e) => e.from == 's3' && e.to == '[*]')
            .single
            .decodedLabel,
        '[a] / LA #0: manyFinal [end=r0] ($expected2000)',
      );
    });

    test('default-budget large-capture compiled scanners stay under Graphviz '
        '16,384-byte quoted-string limit', () {
      // 1. 100% default compileScanner (minimize: true, allocateRegisters: true)
      //    with 1,000 captures (2,000 tag ops -> >20 KB untruncated).
      final defaultLarge = compileScanner(<RuleSpec>[
        RuleSpec('c1000', RulePattern.regexp('${'()' * 1000}a')),
      ]);
      final defaultLargeIr = defaultLarge.toIr();
      final defaultLargeDot = defaultLarge.toDot();
      final defaultLargeMmd = defaultLarge.toMermaid();
      _parseAndValidateDot(defaultLargeDot, ir: defaultLargeIr);
      expect(defaultLargeDot, contains(', ... (+1992 ops)'));
      _parseAndValidateMermaid(defaultLargeMmd, ir: defaultLargeIr);
      expect(defaultLargeMmd, contains(', ... (+1992 ops)'));

      // 2. 100% default compileScanner on multi-branch capturing alternation.
      final branch200 = compileScanner(<RuleSpec>[
        RuleSpec(
          'c200',
          RulePattern.regexp(
            List<String>.generate(200, (i) => '(a$i)').join('|'),
          ),
        ),
      ]);
      final branch200Dot = branch200.toDot();
      final branch200Mmd = branch200.toMermaid();
      _parseAndValidateDot(branch200Dot, ir: branch200.toIr());
      expect(branch200Dot, contains(', ... (+'));
      expect(branch200Dot, contains(' ops)'));
      _parseAndValidateMermaid(branch200Mmd, ir: branch200.toIr());
      expect(branch200Mmd, contains(', ... (+'));

      // 3. Exact 900-capturing-branch alternation under default state/repeat
      //    budgets (allocateRegisters: false keeps unit test <1s while still
      //    emitting 1,800-op commands that would exceed 16,384 B untruncated).
      final pattern900 = List<String>.generate(900, (i) => '(a$i)').join('|');
      final compiled900 = compileScanner(
        <RuleSpec>[RuleSpec('c900', RulePattern.regexp(pattern900))],
        allocateRegisters: false,
      );
      final ir900 = compiled900.toIr();
      final dot900 = compiled900.toDot();
      final mmd900 = compiled900.toMermaid();
      _parseAndValidateDot(dot900, ir: ir900);
      expect(dot900, contains(', ... (+'));
      expect(dot900, contains(' ops)'));
      _parseAndValidateMermaid(mmd900, ir: ir900);
      expect(mmd900, contains(', ... (+'));
      expect(mmd900, contains(' ops)'));
    });

    test('uniform vs split start contexts and pathological rule names', () {
      final uniform = compileScanner(const <RuleSpec>[
        RuleSpec('a', RulePattern.string('a')),
      ]);
      final parsedUniform = _parseAndValidateDot(
        uniform.toDot(),
        ir: uniform.toIr(),
      );
      final uniformStarts = parsedUniform.edges
          .where((e) => e.from.startsWith('__start_'))
          .toList();
      expect(uniformStarts, hasLength(1));
      expect(
        uniformStarts.single.attrs['label'],
        'startOfInput, afterLineTerminator, afterWord, '
        'afterLeadSurrogate, afterNonWord',
      );

      // Compiled scanner with ^, \b, and lone trail surrogate -> multiple starts.
      final multiStart = compileScanner(const <RuleSpec>[
        RuleSpec('bol', RulePattern.regexp(r'^foo', multiLine: true)),
        RuleSpec('word', RulePattern.regexp(r'\bbar\b')),
        RuleSpec('trail', RulePattern.string('\uDC00')),
      ]);
      final parsedMulti = _parseAndValidateDot(
        multiStart.toDot(),
        ir: multiStart.toIr(),
      );
      final multiStarts = parsedMulti.edges
          .where((e) => e.from.startsWith('__start_'))
          .toList();
      expect(multiStarts.length, greaterThan(1));

      // Pathological rule names across accept, EOF, live-LA, and dead-LA.
      final pathological = _buildFullFeatureHandCraftedIr(
        rule0Name: 'r"0\\end\\\n\t\x00\x7F\\N\\G',
        rule1Name: 'r1\u2028\u2029\u0085😀\uD800',
        rule2Name: 'r2\uDC00"\\"',
      );
      final pathDot = emitDot(pathological);
      _parseAndValidateDot(pathDot, ir: pathological);
    });

    test('throws FormatException on invalid ScannerIr', () {
      expect(() => emitDot(_buildInvalidIr()), throwsFormatException);
    });
  });

  group('Mermaid emitter (emitMermaid & CompiledScanner.toMermaid)', () {
    test(
      'structure, coalesced edges, state annotations, and dead LA to [*]',
      () {
        final ordered = _buildFullFeatureHandCraftedIr(
          rule0Name: 'tok',
          rule1Name: 'la1',
          rule2Name: 'la2',
        );
        final unordered = _buildFullFeatureHandCraftedIr(
          rule0Name: 'tok',
          rule1Name: 'la1',
          rule2Name: 'la2',
          unorderedTransitions: true,
        );
        final withoutDead = _buildFullFeatureHandCraftedIr(
          rule0Name: 'tok',
          rule1Name: 'la1',
          rule2Name: 'la2',
          includePureDead: false,
        );

        final m1 = emitMermaid(ordered);
        final m2 = emitMermaid(unordered);
        final m3 = emitMermaid(withoutDead);

        expect(m1, equals(m2));
        expect(m1, equals(m3));

        final parsed = _parseAndValidateMermaid(m1, ir: ordered);

        // State descriptions.
        expect(parsed.decodedState('s0'), 's0');
        expect(
          parsed.decodedState('s1'),
          's1 (accept #0: tok [end=r2], final: r1=pos, saveMarker)',
        );
        expect(parsed.decodedState('s2'), 's2 (accept #1: la1)');
        expect(parsed.decodedState('s3'), 's3 (EOF #2: la2, eofTag: r0=r2)');
        expect(parsed.decodedState('s4'), 's4');

        // Coalesced live transitions from s0.
        final s0ToS1 = parsed.edges
            .where((e) => e.from == 's0' && e.to == 's1')
            .toList();
        expect(s0ToS1, hasLength(2));
        expect(s0ToS1[0].decodedLabel, '[ab] / r0=pos, r1=-1, r2=r0');
        expect(s0ToS1[1].decodedLabel, '[c] / r1=pos');

        // Live LA transition s0 --> s2.
        final s0ToS2 = parsed.edges
            .where((e) => e.from == 's0' && e.to == 's2')
            .single;
        expect(s0ToS2.decodedLabel, '[d] / LA #1: la1 (r0=r2)');

        // Multiple dead LA arcs from s3 to [*].
        final s3Dead = parsed.edges
            .where((e) => e.from == 's3' && e.to == '[*]')
            .toList();
        expect(s3Dead, hasLength(2));
        expect(s3Dead[0].decodedLabel, '[a] / LA #1: la1 (r1=pos)');
        expect(s3Dead[1].decodedLabel, '[bc] / LA #2: la2');
      },
    );

    test('complement shorthand and >12-range truncation in Mermaid', () {
      final unicodeLetters = compileScanner(const <RuleSpec>[
        RuleSpec('letters', RulePattern.regexp(r'\p{L}+')),
      ]);
      final lettersMermaid = unicodeLetters.toMermaid();
      _parseAndValidateMermaid(lettersMermaid, ir: unicodeLetters.toIr());
      expect(lettersMermaid, contains('... (+'));

      final manyIr = _build2000AlternatingRangesIr();
      final manyMermaid = emitMermaid(manyIr);
      final parsed = _parseAndValidateMermaid(manyMermaid, ir: manyIr);
      final edge = parsed.edges
          .where((e) => e.from == 's0' && e.to == 's1')
          .single;
      expect(edge.decodedLabel, contains('... (+1992 ranges)]'));
    });

    test('adversarial escaping stress suite eliminates all Mermaid lexer '
        'and comment-stripping hazards', () {
      const adversarialStrings = <String>[
        ':',
        '::',
        ':::',
        '"',
        r'\"',
        r'\',
        r'\\',
        ';',
        '#',
        '#58;',
        '%',
        '%%',
        '%% comment injection',
        '&',
        '<',
        '>',
        '<script>alert(1)</script>',
        '{',
        '}',
        '[',
        ']',
        '[*]',
        '--',
        '---',
        '-->',
        'a-->b',
        '\n\r\t',
        '\x00\x01\x1F\x7F',
        '\u0080\u0085\u009F\u2028\u2029',
        'emoji😀pair',
        'loneLead\uD800andTrail\uDC00',
        '->boundary',
        '%boundary',
        ';boundary',
        '"boundary',
        ':boundary',
      ];

      // Test every adversarial string as rule names in accept/EOF/LA positions.
      for (var i = 0; i < adversarialStrings.length; i += 3) {
        final n0 = adversarialStrings[i];
        final n1 = adversarialStrings[(i + 1) % adversarialStrings.length];
        final n2 = adversarialStrings[(i + 2) % adversarialStrings.length];
        final ir = _buildFullFeatureHandCraftedIr(
          rule0Name: n0,
          rule1Name: n1,
          rule2Name: n2,
        );
        final mermaid = emitMermaid(ir);
        _parseAndValidateMermaid(mermaid, ir: ir);
      }

      // Also test matching literals containing Mermaid syntax characters
      // (hyphen ranges, double-dash, quotes, colons, %, brackets, backslash).
      final compiled = compileScanner(const <RuleSpec>[
        RuleSpec('comment', RulePattern.string('%%')),
        RuleSpec('arrow', RulePattern.string('-->')),
        RuleSpec('classOp', RulePattern.string(':::')),
        RuleSpec('star', RulePattern.string('[*]')),
        RuleSpec('punct', RulePattern.regexp(r'[:;"#%<>{}\[\]\\-]+')),
      ]);
      final mermaid = compiled.toMermaid();
      _parseAndValidateMermaid(mermaid, ir: compiled.toIr());
    });

    test('neutralizes Mermaid stateDiagram.jison direction (TB|BT|RL|LR) '
        'lexer hijack across all sites and E2E compiled repros', () {
      const directionNames = <String>[
        'direction LR',
        'direction TB',
        'direction BT',
        'direction RL',
        'DIRECTION lr',
        'redirection tb',
        'my_direction   RL',
        'direction\u00A0LR',
        'direction\u2003TB and DIRECTION\u3000rl',
        'direction\uFEFFbt',
      ];

      for (final name in directionNames) {
        final ir = _buildFullFeatureHandCraftedIr(
          rule0Name: name,
          rule1Name: name,
          rule2Name: name,
        );
        final mermaid = emitMermaid(ir);
        final parsed = _parseAndValidateMermaid(mermaid, ir: ir);

        // Escaped form uses #100; ('d') or #68; ('D') to break the lexer rule.
        expect(
          mermaid.contains('#100;irection') ||
              mermaid.contains('#68;IRECTION') ||
              mermaid.contains('#68;irection'),
          isTrue,
          reason: 'Expected #100;/#68; entity neutralization for "$name"',
        );

        // Lossless decode across accept state, EOF state, live LA, and dead LA.
        expect(
          parsed.decodedState('s1'),
          's1 (accept #0: $name [end=r2], final: r1=pos, saveMarker)',
        );
        expect(
          parsed.decodedState('s3'),
          's3 (EOF #2: $name, eofTag: r0=r2)',
        );
        final liveLa = parsed.edges
            .where((e) => e.from == 's0' && e.to == 's2')
            .single;
        expect(liveLa.decodedLabel, '[d] / LA #1: $name (r0=r2)');
        final deadLa = parsed.edges
            .where((e) => e.from == 's3' && e.to == '[*]')
            .toList();
        expect(deadLa, hasLength(2));
        expect(deadLa[0].decodedLabel, '[a] / LA #1: $name (r1=pos)');
        expect(deadLa[1].decodedLabel, '[bc] / LA #2: $name');
      }

      // E2E Repro A: accept state rule named 'direction LR'.
      final reproA = compileScanner(const <RuleSpec>[
        RuleSpec('direction LR', RulePattern.string('a')),
      ]);
      final reproAMmd = reproA.toMermaid();
      final parsedA = _parseAndValidateMermaid(reproAMmd, ir: reproA.toIr());
      expect(reproAMmd, contains('#100;irection LR'));
      expect(
        parsedA.states.keys.any(
          (id) => parsedA.decodedState(id).contains('accept #0: direction LR'),
        ),
        isTrue,
      );

      // E2E Repro B: EOF state + dead lookahead edge rule named 'direction TB'.
      final reproB = compileScanner(const <RuleSpec>[
        RuleSpec('direction TB', RulePattern.regexp(r'a\b')),
        RuleSpec('ab', RulePattern.string('ab')),
      ]);
      final reproBMmd = reproB.toMermaid();
      final parsedB = _parseAndValidateMermaid(reproBMmd, ir: reproB.toIr());
      expect(reproBMmd, contains('#100;irection TB'));
      expect(
        parsedB.states.keys.any(
          (id) => parsedB.decodedState(id).contains('EOF #0: direction TB'),
        ),
        isTrue,
      );
      expect(
        parsedB.edges.any(
          (e) =>
              e.to == '[*]' && e.decodedLabel.contains('LA #0: direction TB'),
        ),
        isTrue,
      );

      // Validator self-check: rejects unescaped direction directives and
      // non-canonical entity digit formats (+35, 0x23, 035, leading space).
      expect(
        () => _parseAndValidateMermaid(
          'stateDiagram-v2\n'
          '  state "s0 (accept #35;0#58; direction LR)" as s0\n',
        ),
        throwsA(isA<TestFailure>()),
      );
      expect(
        () => _parseAndValidateMermaid(
          'stateDiagram-v2\n'
          '  state "s0" as s0\n'
          '  s0 --> [*] : #91;a#93; / LA #35;0#58; direction\u00A0TB\n',
        ),
        throwsA(isA<TestFailure>()),
      );
      for (final badEntity in const <String>[
        '#+35;',
        '#0x23;',
        '#035;',
        '# 35;',
      ]) {
        expect(
          () => _parseAndValidateMermaid(
            'stateDiagram-v2\n'
            '  state "s0 $badEntity" as s0\n',
          ),
          throwsA(isA<TestFailure>()),
          reason: 'Validator must reject non-canonical entity "$badEntity"',
        );
      }
    });

    test('throws FormatException on invalid ScannerIr', () {
      expect(() => emitMermaid(_buildInvalidIr()), throwsFormatException);
    });
  });

  group('End-to-end CompiledScanner interchange integration', () {
    test('CalcScanner-like multi-rule lexer validates across JSON, DOT, and '
        'Mermaid', () {
      final compiled = compileScanner(const <RuleSpec>[
        RuleSpec('letKw', RulePattern.string('let')),
        RuleSpec('inKw', RulePattern.string('in')),
        RuleSpec('callId', RulePattern.regexp(r'(?<fn>[A-Za-z_]\w*)(?=\()')),
        RuleSpec('ident', RulePattern.regexp(r'[A-Za-z_]\w*')),
        RuleSpec(
          'number',
          RulePattern.regexp(r'(?<whole>\d+)(?:\.(?<frac>\d+))?'),
        ),
        RuleSpec('arrow', RulePattern.string('=>')),
        RuleSpec('op', RulePattern.regexp(r'[+\-*/=()]')),
        RuleSpec('ws', RulePattern.regexp(r'[ \t\r\n]+')),
      ]);

      final ir = compiled.toIr();
      expect(compiled.nonNullCaptureGroups(2), <int>{1});
      expect(compiled.nonNullCaptureGroups(4), <int>{1});

      // JSON round-trip.
      final prettyJson = compiled.toJson();
      final compactJson = compiled.toJson(pretty: false);
      expect(compactJson.contains('\n'), isFalse);
      final decoded = ScannerIr.fromJson(
        jsonDecode(prettyJson) as Map<String, Object?>,
      );
      expect(decoded, equals(ir));

      // DOT and Mermaid validation.
      final dotDefault = compiled.toDot();
      final dotCustom = compiled.toDot(graphName: 'Calc "v1" \\ lexer');
      _parseAndValidateDot(dotDefault, ir: ir);
      _parseAndValidateDot(dotCustom, ir: ir);
      _parseAndValidateMermaid(compiled.toMermaid(), ir: ir);

      // Verify scanning a real expression through round-tripped IR.
      const src = 'let x = foo(12.5) + 3';
      final tokens = <(String, String)>[];
      var pos = 0;
      while (pos < src.length) {
        final m = interpretScannerIr(decoded, src, pos);
        expect(m, isNotNull, reason: 'Failed to match at offset $pos');
        expect(m!.end, greaterThan(pos));
        final ruleName = decoded.rules[m.ruleId].name;
        if (ruleName != 'ws') {
          tokens.add((ruleName, src.substring(m.start, m.end)));
        }
        pos = m.end;
      }
      expect(tokens, const <(String, String)>[
        ('letKw', 'let'),
        ('ident', 'x'),
        ('op', '='),
        ('callId', 'foo'),
        ('op', '('),
        ('number', '12.5'),
        ('op', ')'),
        ('op', '+'),
        ('number', '3'),
      ]);
    });
  });
}
