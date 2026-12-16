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

import '../dfa/ir.dart';

const int _maxDisplayedRanges = 12;
const int _truncatedPrefixRanges = 8;
const int _maxDisplayedTagOps = 12;
const int _truncatedPrefixTagOps = 8;

typedef _EdgeKey = (
  int? to,
  int tagCmd,
  int? lookaheadAcceptRule,
  int lookaheadTagCmd,
);

/// Renders canonical [ir] as a Graphviz DOT `digraph`.
///
/// Validates [ir] via [ScannerIr.validate] before emitting and throws
/// [FormatException] if any IR invariant is violated.
///
/// Coalesces start contexts by target state, coalesces parallel transitions
/// sharing the same `(to, tagCmd, lookaheadAcceptRule, lookaheadTagCmd)`
/// 4-tuple into merged UTF-16 character-class labels (using lossless complement
/// shorthand and bounded display for very large classes and tag commands),
/// renders accepting and EOF-accepting states with `shape=doublecircle`, marks
/// fallback states with `style=dashed`, and renders dead lookahead arcs via
/// dedicated dashed boxes.
String emitDot(ScannerIr ir, {String graphName = 're2dart'}) {
  ir.validate();

  final classRanges = _buildClassRanges(ir.alphabet);
  final out = StringBuffer()
    ..writeln('digraph "${_escapeDotString(graphName)}" {')
    ..writeln('  rankdir=LR;')
    ..writeln('  node [shape=circle];');

  // Coalesced start context arrows.
  final startByState = _groupStartContexts(ir.startStates);
  for (final entry in startByState.entries) {
    final stateId = entry.key;
    final contexts = entry.value.join(', ');
    out
      ..writeln('  __start_$stateId [shape=point, label=""];')
      ..writeln(
        '  __start_$stateId -> s$stateId '
        '[label="${_escapeDotString(contexts)}"];',
      );
  }

  // State declarations.
  for (final s in ir.states) {
    final isAccepting = s.acceptRule != null || s.eofAcceptRule != null;
    final shape = isAccepting ? 'doublecircle' : 'circle';
    final lines = <String>['s${s.id}'];

    if (s.acceptRule != null) {
      final rule = ir.rules[s.acceptRule!];
      final endSuffix = rule.matchEndReg != null
          ? ' [end=r${rule.matchEndReg}]'
          : '';
      lines.add('#${rule.id}: ${rule.name}$endSuffix');
      if (s.finalTagCmd != 0 && ir.tagCommands[s.finalTagCmd].isNotEmpty) {
        lines.add('final: ${_formatTagCmd(ir.tagCommands[s.finalTagCmd])}');
      }
    } else if (s.eofAcceptRule != null) {
      final rule = ir.rules[s.eofAcceptRule!];
      final endSuffix = rule.matchEndReg != null
          ? ' [end=r${rule.matchEndReg}]'
          : '';
      lines.add('EOF #${rule.id}: ${rule.name}$endSuffix');
      if (s.eofTagCmd != 0 && ir.tagCommands[s.eofTagCmd].isNotEmpty) {
        lines.add('eofTag: ${_formatTagCmd(ir.tagCommands[s.eofTagCmd])}');
      }
    }

    if (s.saveMarker) {
      lines.add('[saveMarker]');
    }

    final escapedLabel = lines.map(_escapeDotString).join(r'\n');
    final styleAttr = s.saveMarker ? ', style=dashed' : '';
    out.writeln('  s${s.id} [shape=$shape$styleAttr, label="$escapedLabel"];');
  }

  // Coalesced edges and dead lookahead arcs.
  for (final s in ir.states) {
    final edges = _coalesceEdges(s.transitions, classRanges);
    var deadLaIdx = 0;
    for (final (key, mergedRanges) in edges) {
      final (to, tagCmd, lookaheadAcceptRule, lookaheadTagCmd) = key;
      final rangeLabel = _formatRanges(mergedRanges);

      if (to != null) {
        final parts = <String>[rangeLabel];
        if (lookaheadAcceptRule != null) {
          final laRule = ir.rules[lookaheadAcceptRule];
          final laEndSuffix = laRule.matchEndReg != null
              ? ' [end=r${laRule.matchEndReg}]'
              : '';
          final laOps = lookaheadTagCmd != 0
              ? ir.tagCommands[lookaheadTagCmd]
              : const <IrTagOp>[];
          final laTagSuffix = laOps.isNotEmpty
              ? ' (${_formatTagCmd(laOps)})'
              : '';
          parts.add('LA #${laRule.id}: ${laRule.name}$laEndSuffix$laTagSuffix');
        }
        if (tagCmd != 0 && ir.tagCommands[tagCmd].isNotEmpty) {
          parts.add(_formatTagCmd(ir.tagCommands[tagCmd]));
        }
        out.writeln(
          '  s${s.id} -> s$to [label="${_escapeDotString(parts.join(' / '))}"];',
        );
      } else if (lookaheadAcceptRule != null) {
        final deadNodeId = 's${s.id}_dead_la_${deadLaIdx++}';
        final laRule = ir.rules[lookaheadAcceptRule];
        final laEndSuffix = laRule.matchEndReg != null
            ? ' [end=r${laRule.matchEndReg}]'
            : '';
        final deadLines = <String>[
          'LA #${laRule.id}: ${laRule.name}$laEndSuffix',
        ];
        if (lookaheadTagCmd != 0 &&
            ir.tagCommands[lookaheadTagCmd].isNotEmpty) {
          deadLines.add(_formatTagCmd(ir.tagCommands[lookaheadTagCmd]));
        }
        final escapedDeadLabel = deadLines.map(_escapeDotString).join(r'\n');
        out
          ..writeln(
            '  $deadNodeId [shape=box, style=dashed, '
            'label="$escapedDeadLabel"];',
          )
          ..writeln(
            '  s${s.id} -> $deadNodeId '
            '[style=dashed, label="${_escapeDotString(rangeLabel)}"];',
          );
      }
    }
  }

  out.writeln('}');
  return out.toString();
}

List<List<(int, int)>> _buildClassRanges(IrAlphabet alphabet) {
  final byClass = List<List<(int, int)>>.generate(
    alphabet.classCount,
    (_) => <(int, int)>[],
  );
  for (final r in alphabet.ranges) {
    byClass[r.classId].add((r.start, r.end));
  }
  return byClass;
}

Map<int, List<String>> _groupStartContexts(IrStartStates startStates) {
  final startEntries = <(String, int)>[
    ('startOfInput', startStates.startOfInput),
    ('afterLineTerminator', startStates.afterLineTerminator),
    ('afterWord', startStates.afterWord),
    if (startStates.afterUnicodeIgnoreCaseWord != startStates.afterWord)
      ('afterUnicodeIgnoreCaseWord', startStates.afterUnicodeIgnoreCaseWord),
    ('afterLeadSurrogate', startStates.afterLeadSurrogate),
    ('afterNonWord', startStates.afterNonWord),
  ];
  final grouped = <int, List<String>>{};
  for (final (name, stateId) in startEntries) {
    grouped.putIfAbsent(stateId, () => <String>[]).add(name);
  }
  return grouped;
}

List<(_EdgeKey, List<(int, int)>)> _coalesceEdges(
  List<IrTransition> transitions,
  List<List<(int, int)>> classRanges,
) {
  final byKey = <_EdgeKey, List<int>>{};
  for (final t in transitions) {
    if (t.to == null && t.lookaheadAcceptRule == null) {
      continue;
    }
    final key = (t.to, t.tagCmd, t.lookaheadAcceptRule, t.lookaheadTagCmd);
    byKey.putIfAbsent(key, () => <int>[]).add(t.classId);
  }

  final grouped = <(_EdgeKey, List<(int, int)>)>[];
  for (final entry in byKey.entries) {
    final raw = <(int, int)>[];
    for (final classId in entry.value) {
      raw.addAll(classRanges[classId]);
    }
    raw.sort(
      (a, b) => a.$1 != b.$1 ? a.$1.compareTo(b.$1) : a.$2.compareTo(b.$2),
    );
    final merged = <(int, int)>[];
    for (final (start, end) in raw) {
      if (merged.isNotEmpty && merged.last.$2 >= start) {
        final (prevStart, prevEnd) = merged.last;
        merged[merged.length - 1] = (prevStart, end > prevEnd ? end : prevEnd);
      } else {
        merged.add((start, end));
      }
    }
    grouped.add((entry.key, merged));
  }

  grouped.sort((a, b) {
    final ka = a.$1;
    final kb = b.$1;
    final liveA = ka.$1 != null ? 0 : 1;
    final liveB = kb.$1 != null ? 0 : 1;
    if (liveA != liveB) return liveA.compareTo(liveB);
    final toA = ka.$1 ?? 0;
    final toB = kb.$1 ?? 0;
    if (toA != toB) return toA.compareTo(toB);
    final firstA = a.$2.first.$1;
    final firstB = b.$2.first.$1;
    if (firstA != firstB) return firstA.compareTo(firstB);
    if (ka.$2 != kb.$2) return ka.$2.compareTo(kb.$2);
    final laA = ka.$3 ?? -1;
    final laB = kb.$3 ?? -1;
    if (laA != laB) return laA.compareTo(laB);
    return ka.$4.compareTo(kb.$4);
  });

  return grouped;
}

String _formatRanges(List<(int, int)> merged) {
  var coveredCount = 0;
  final complement = <(int, int)>[];
  var cursor = 0;
  for (final (start, end) in merged) {
    coveredCount += end - start;
    if (cursor < start) {
      complement.add((cursor, start));
    }
    cursor = end;
  }
  if (cursor < 0x10000) {
    complement.add((cursor, 0x10000));
  }

  final isNegated =
      complement.isNotEmpty &&
      coveredCount > 0x8000 &&
      complement.length <= merged.length;
  final displayRanges = isNegated ? complement : merged;

  final buf = StringBuffer(isNegated ? '[^' : '[');
  final limit = displayRanges.length <= _maxDisplayedRanges
      ? displayRanges.length
      : _truncatedPrefixRanges;
  for (var i = 0; i < limit; i++) {
    final (start, end) = displayRanges[i];
    final last = end - 1;
    if (start == last) {
      buf.write(_formatCodeUnit(start));
    } else if (last == start + 1) {
      buf
        ..write(_formatCodeUnit(start))
        ..write(_formatCodeUnit(last));
    } else {
      buf
        ..write(_formatCodeUnit(start))
        ..write('-')
        ..write(_formatCodeUnit(last));
    }
  }
  if (displayRanges.length > _maxDisplayedRanges) {
    buf.write(
      ' ... (+${displayRanges.length - _truncatedPrefixRanges} ranges)',
    );
  }
  buf.write(']');
  return buf.toString();
}

String _formatCodeUnit(int cu) {
  switch (cu) {
    case 0x09:
      return r'\t';
    case 0x0A:
      return r'\n';
    case 0x0B:
      return r'\v';
    case 0x0C:
      return r'\f';
    case 0x0D:
      return r'\r';
    case 0x5C:
      return r'\\';
    case 0x2D:
      return r'\-';
    case 0x5B:
      return r'\[';
    case 0x5D:
      return r'\]';
    case 0x5E:
      return r'\^';
  }
  if (cu >= 0x20 && cu <= 0x7E) {
    return String.fromCharCode(cu);
  }
  if (cu < 0x20 || cu == 0x7F) {
    return '\\x${cu.toRadixString(16).toUpperCase().padLeft(2, '0')}';
  }
  return '\\u${cu.toRadixString(16).toUpperCase().padLeft(4, '0')}';
}

String _formatTagCmd(List<IrTagOp> ops) {
  final limit = ops.length <= _maxDisplayedTagOps
      ? ops.length
      : _truncatedPrefixTagOps;
  final items = <String>[
    for (var i = 0; i < limit; i++)
      switch (ops[i].op) {
        IrTagOpKind.setPos => 'r${ops[i].dst}=pos',
        IrTagOpKind.setNeg => 'r${ops[i].dst}=-1',
        IrTagOpKind.copy => 'r${ops[i].dst}=r${ops[i].src}',
      },
  ];
  if (ops.length > _maxDisplayedTagOps) {
    items.add('... (+${ops.length - _truncatedPrefixTagOps} ops)');
  }
  return items.join(', ');
}

String _escapeDotString(String text) {
  final buf = StringBuffer();
  for (var i = 0; i < text.length; i++) {
    final cu = text.codeUnitAt(i);
    if (cu == 0x5C) {
      buf.write(r'\\');
    } else if (cu == 0x22) {
      buf.write(r'\"');
    } else if (cu == 0x0A) {
      buf.write(r'\\n');
    } else if (cu == 0x0D) {
      buf.write(r'\\r');
    } else if (cu == 0x09) {
      buf.write(r'\\t');
    } else if (cu < 0x20 || cu == 0x7F) {
      buf.write('\\\\x${cu.toRadixString(16).toUpperCase().padLeft(2, '0')}');
    } else if ((cu >= 0x80 && cu <= 0x9F) || cu == 0x2028 || cu == 0x2029) {
      buf.write('\\\\u${cu.toRadixString(16).toUpperCase().padLeft(4, '0')}');
    } else if (cu >= 0xD800 && cu <= 0xDFFF) {
      if (cu <= 0xDBFF && i + 1 < text.length) {
        final next = text.codeUnitAt(i + 1);
        if (next >= 0xDC00 && next <= 0xDFFF) {
          buf.write(text.substring(i, i + 2));
          i++;
          continue;
        }
      }
      buf.write('\\\\u${cu.toRadixString(16).toUpperCase().padLeft(4, '0')}');
    } else {
      buf.writeCharCode(cu);
    }
  }
  return buf.toString();
}
