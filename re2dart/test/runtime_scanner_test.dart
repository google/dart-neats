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

import 'package:re2dart/re2dart.dart';
import 'package:re2dart/src/runtime/lazy_source_span.dart'
    show debugHasComputedLineStarts;
import 'package:source_span/source_span.dart';
import 'package:test/test.dart';

final class _Token {
  const _Token(this.kind, this.text, this.span);

  final String kind;
  final String text;
  final FileSpan span;
}

final class _PullTestScanner extends Scanner<_Token> {
  _PullTestScanner(super.source, {super.sourceUrl});

  int skipNullCount = 0;

  void _skipWhitespace() {
    // Trivia action returning void.
  }

  _Token? _maybeToken(String kind) {
    final text = source.substring(matchStart, matchEnd);
    if (text == 'SKIP') {
      skipNullCount++;
      return null;
    }
    return _Token(kind, text, match);
  }

  int parseCapture(String text, int start, int end) =>
      parseIntCapture(text, start, end);

  void exposeSetMatchRange(int start, int end) => setMatchRange(start, end);

  @override
  _Token? scan() {
    while (position < source.length) {
      final start = position;
      final c = source.codeUnitAt(position);
      // Whitespace (void trivia skip).
      if (c == 0x20 || c == 0x09 || c == 0x0A || c == 0x0D) {
        position++;
        while (position < source.length) {
          final next = source.codeUnitAt(position);
          if (next == 0x20 || next == 0x09 || next == 0x0A || next == 0x0D) {
            position++;
          } else {
            break;
          }
        }
        setMatchRange(start, position);
        _skipWhitespace();
        continue;
      }
      // Digits.
      if (c >= 0x30 && c <= 0x39) {
        position++;
        while (position < source.length) {
          final next = source.codeUnitAt(position);
          if (next >= 0x30 && next <= 0x39) {
            position++;
          } else {
            break;
          }
        }
        setMatchRange(start, position);
        return _Token('int', source.substring(matchStart, matchEnd), match);
      }
      // ASCII letters (nullable return skip for 'SKIP').
      if ((c >= 0x41 && c <= 0x5A) || (c >= 0x61 && c <= 0x7A)) {
        position++;
        while (position < source.length) {
          final next = source.codeUnitAt(position);
          if ((next >= 0x41 && next <= 0x5A) ||
              (next >= 0x61 && next <= 0x7A)) {
            position++;
          } else {
            break;
          }
        }
        setMatchRange(start, position);
        final result = _maybeToken('ident');
        if (result != null) {
          return result;
        }
        continue;
      }
      onUnmatched(file.span(position, position + 1));
    }
    return null;
  }
}

final class _CustomUnmatchedException implements Exception {
  const _CustomUnmatchedException(this.span);

  final FileSpan span;
}

final class _CustomUnmatchedScanner extends _PullTestScanner {
  _CustomUnmatchedScanner(super.source, {super.sourceUrl});

  @override
  Never onUnmatched(FileSpan span) => throw _CustomUnmatchedException(span);
}

final class _CatchAllScanner extends Scanner<String> {
  _CatchAllScanner(super.source);

  @override
  String? scan() {
    if (position >= source.length) {
      return null;
    }
    final start = position;
    position++;
    setMatchRange(start, position);
    return match.text;
  }
}

abstract class _SinkScannerBase extends Scanner<void> {
  _SinkScannerBase(super.source);

  final List<String> events = <String>[];
}

final class _SinkScanner extends _SinkScannerBase {
  _SinkScanner(super.source);

  @override
  void scan() {
    while (position < source.length) {
      final start = position;
      final c = source.codeUnitAt(position);
      if (c == 0x20) {
        position++;
        continue;
      }
      position++;
      setMatchRange(start, position);
      events.add(match.text);
    }
  }
}

void main() {
  group('Annotations and enums', () {
    test('enum values and TableCompression alias', () {
      expect(
        ScannerMode.values,
        equals([ScannerMode.code, ScannerMode.table, ScannerMode.regexp]),
      );
      expect(
        CodeStrategy.values,
        equals([
          CodeStrategy.loopSwitch,
          CodeStrategy.nestedIfs,
          CodeStrategy.classSwitch,
          CodeStrategy.stateFunctions,
        ]),
      );
      expect(
        TableLayout.values,
        equals([
          TableLayout.auto,
          TableLayout.equivalenceStride,
          TableLayout.rowDisplacement,
        ]),
      );
      expect(
        identical(TableCompression.auto, TableLayout.auto),
        isTrue,
      );
      expect(
        identical(
          TableCompression.equivalenceStride,
          TableLayout.equivalenceStride,
        ),
        isTrue,
      );
      expect(
        identical(
          TableCompression.rowDisplacement,
          TableLayout.rowDisplacement,
        ),
        isTrue,
      );
      TableCompression acceptAlias(TableCompression v) => v;
      expect(
        acceptAlias(TableLayout.rowDisplacement),
        equals(TableLayout.rowDisplacement),
      );

      expect(
        MatchPolicy.values,
        equals([MatchPolicy.longestMatch, MatchPolicy.leftmostFirst]),
      );
    });

    test('ScannerConfig defaults, custom values, equality, and asserts', () {
      const defaults = ScannerConfig();
      expect(defaults.mode, equals(ScannerMode.code));
      expect(defaults.unicode, isTrue);
      expect(defaults.codeStrategy, equals(CodeStrategy.loopSwitch));
      expect(defaults.tableLayout, equals(TableLayout.auto));
      expect(defaults.maxRepeat, equals(1000));
      expect(defaults.maxTnfaStates, isNull);
      expect(defaults.maxTdfaStates, isNull);

      const custom = ScannerConfig(
        mode: ScannerMode.table,
        unicode: false,
        codeStrategy: CodeStrategy.nestedIfs,
        tableLayout: TableLayout.rowDisplacement,
        maxRepeat: 50,
        maxTnfaStates: 1000,
        maxTdfaStates: 500,
      );
      const customCopy = ScannerConfig(
        mode: ScannerMode.table,
        unicode: false,
        codeStrategy: CodeStrategy.nestedIfs,
        tableLayout: TableLayout.rowDisplacement,
        maxRepeat: 50,
        maxTnfaStates: 1000,
        maxTdfaStates: 500,
      );
      expect(custom, equals(customCopy));
      expect(custom.hashCode, equals(customCopy.hashCode));
      expect(custom, isNot(equals(defaults)));
      expect(custom.toString(), contains('ScannerMode.table'));
      expect(custom.toString(), contains('maxRepeat: 50'));

      expect(
        () => ScannerConfig(maxRepeat: -1),
        throwsA(isA<AssertionError>()),
      );
      expect(
        () => ScannerConfig(maxTnfaStates: 0),
        throwsA(isA<AssertionError>()),
      );
      expect(
        () => ScannerConfig(maxTdfaStates: 0),
        throwsA(isA<AssertionError>()),
      );
    });

    test('ScanRule and ScanRule.string defaults, custom flags, equality', () {
      const rule = ScanRule(r'[a-z]+');
      expect(rule.pattern, equals(r'[a-z]+'));
      expect(rule.isLiteral, isFalse);
      expect(rule.caseSensitive, isTrue);
      expect(rule.multiLine, isFalse);
      expect(rule.dotAll, isFalse);

      const customRule = ScanRule(
        r'^.$',
        caseSensitive: false,
        multiLine: true,
        dotAll: true,
      );
      expect(customRule.isLiteral, isFalse);
      expect(customRule.caseSensitive, isFalse);
      expect(customRule.multiLine, isTrue);
      expect(customRule.dotAll, isTrue);
      expect(customRule.toString(), contains('multiLine: true'));

      const literal = ScanRule.string('if');
      expect(literal.pattern, equals('if'));
      expect(literal.isLiteral, isTrue);
      expect(literal.caseSensitive, isTrue);
      expect(literal.multiLine, isFalse);
      expect(literal.dotAll, isFalse);
      expect(literal.toString(), contains('ScanRule.string(if'));

      const ciLiteral = ScanRule.string('SELECT', caseSensitive: false);
      expect(ciLiteral.isLiteral, isTrue);
      expect(ciLiteral.caseSensitive, isFalse);

      expect(const ScanRule('if'), isNot(equals(const ScanRule.string('if'))));
      expect(const ScanRule('a'), equals(const ScanRule('a')));
      expect(
        const ScanRule('a').hashCode,
        equals(const ScanRule('a').hashCode),
      );
      expect(
        const ScanRule.string('a').hashCode,
        equals(const ScanRule.string('a').hashCode),
      );
    });
  });

  group('Public barrel export surface', () {
    test('exposes runtime API cleanly alongside package:source_span', () {
      final url = Uri.parse('package:re2dart/smoke.dart');
      final span = createLazySourceFile('abc', url: url).span(0, 3);
      expect(span, isA<FileSpan>());
      expect(span.text, equals('abc'));
      expect(span.sourceUrl, equals(url));

      // Verify table runner helpers are exported without dart:typed_data import.
      final matchOut = createTableMatchOut();
      expect(matchOut.length, equals(2));

      expect(decodeScannerTable(''), isEmpty);
      expect(encodeScannerTable(const <int>[]), equals(''));
      final roundTrip = decodeScannerTable(
        encodeScannerTable(const <int>[0, 0x7FFF, 0x8000, 0xD800, 0xFFFF]),
      );
      expect(
        roundTrip,
        equals(const <int>[0, 0x7FFF, 0x8000, 0xD800, 0xFFFF]),
      );
      expect(() => decodeScannerTable('AA=='), throwsArgumentError);
      expect(() => decodeScannerTable('***'), throwsFormatException);
      expect(() => encodeScannerTable(const <int>[-1]), throwsRangeError);
      expect(() => encodeScannerTable(const <int>[0x10000]), throwsRangeError);

      final table = ScannerTable.equivalenceStride(
        asciiEc: decodeScannerTable(
          encodeScannerTable(List<int>.filled(128, 1)),
        ),
        bmpHigh: decodeScannerTable(
          encodeScannerTable(List<int>.filled(1024, 0)),
        ),
        bmpLow: decodeScannerTable(encodeScannerTable(List<int>.filled(64, 1))),
        classCount: 2,
        strideShift: 1,
        startOfInput: 0,
        afterLineTerminator: 0,
        afterWord: 0,
        afterLeadSurrogate: 0,
        afterNonWord: 0,
        unicode: true,
        needsMarker: false,
        isLongestMatch: true,
        registerCount: 0,
        maxSpecial: 0,
        stateAcceptRule: decodeScannerTable(encodeScannerTable(const <int>[0])),
        stateEofAcceptRule: decodeScannerTable(
          encodeScannerTable(const <int>[0]),
        ),
        trans: decodeScannerTable(encodeScannerTable(const <int>[0, 0])),
      );
      validateScannerTable(table);
      expect(createTableRegisters(table), isNull);
      expect(runTableMatch(table, 'abc', 0, null, matchOut), equals(-1));
      expect(runTableMatchAt(table, 'abc', 0, null, matchOut), equals(-1));
    });
  });

  group('Scanner<T> pull scanning', () {
    test('lazy file, sourceUrl propagation, and initial state', () {
      final url = Uri.parse('file:///input.calc');
      final scanner = _PullTestScanner('123\n456', sourceUrl: url);

      expect(scanner.source, equals('123\n456'));
      expect(scanner.position, equals(0));
      expect(scanner.matchStart, equals(0));
      expect(scanner.matchEnd, equals(0));

      final f1 = scanner.file;
      final f2 = scanner.file;
      expect(identical(f1, f2), isTrue);
      expect(f1.url, equals(url));
      expect(debugHasComputedLineStarts(f1), isFalse);

      final initialMatch = scanner.match;
      expect(initialMatch.start.offset, equals(0));
      expect(initialMatch.end.offset, equals(0));
      expect(initialMatch.sourceUrl, equals(url));
      expect(debugHasComputedLineStarts(f1), isFalse);

      scanner.exposeSetMatchRange(4, 7);
      expect(scanner.matchStart, equals(4));
      expect(scanner.matchEnd, equals(7));
      expect(scanner.match.text, equals('456'));
      expect(debugHasComputedLineStarts(f1), isFalse);
    });

    test('scans tokens, skips void trivia and nullable nulls until EOF', () {
      final url = Uri.parse('file:///tokens.txt');
      final scanner = _PullTestScanner(
        '  42\tSKIP\nfoo  SKIP 7  ',
        sourceUrl: url,
      );

      final tokens = <_Token>[];
      for (var tok = scanner.scan(); tok != null; tok = scanner.scan()) {
        tokens.add(tok);
      }
      // Repeated scan() at EOF remains null.
      expect(scanner.scan(), isNull);
      expect(scanner.scan(), isNull);
      expect(scanner.position, equals(scanner.source.length));
      expect(scanner.skipNullCount, equals(2));

      expect(tokens.length, equals(3));
      expect(tokens[0].kind, equals('int'));
      expect(tokens[0].text, equals('42'));
      expect(tokens[0].span.start.offset, equals(2));
      expect(tokens[0].span.end.offset, equals(4));
      expect(tokens[0].span.sourceUrl, equals(url));

      expect(tokens[1].kind, equals('ident'));
      expect(tokens[1].text, equals('foo'));
      expect(tokens[1].span.start.offset, equals(10));
      expect(tokens[1].span.end.offset, equals(13));

      expect(tokens[2].kind, equals('int'));
      expect(tokens[2].text, equals('7'));
      expect(tokens[2].span.start.offset, equals(20));
      expect(tokens[2].span.end.offset, equals(21));

      // Still zero newline scans until line/column is actually requested.
      expect(debugHasComputedLineStarts(scanner.file), isFalse);
      expect(tokens[1].span.start.line, equals(1));
      expect(tokens[1].span.start.column, equals(0));
      expect(debugHasComputedLineStarts(scanner.file), isTrue);
    });

    test('manual position reset/seek re-scans from new offset', () {
      final scanner = _PullTestScanner('10 20');
      expect(scanner.scan()?.text, equals('10'));
      expect(scanner.scan()?.text, equals('20'));
      expect(scanner.scan(), isNull);

      scanner.position = 0;
      expect(scanner.scan()?.text, equals('10'));
      scanner.position = 3;
      expect(scanner.scan()?.text, equals('20'));
    });
  });

  group('Scanner<void> push/sink scanning', () {
    test(
      'drains full input in one scan() call and works via Scanner<void>',
      () {
        final sink = _SinkScanner('h i !');
        sink.scan();
        expect(sink.events, equals(['h', 'i', '!']));
        expect(sink.position, equals(sink.source.length));

        // Second call at EOF is a no-op.
        sink.scan();
        expect(sink.events, equals(['h', 'i', '!']));

        // Dispatch through statically typed Scanner<void>.
        final Scanner<void> asBase = _SinkScanner('a b');
        asBase.scan();
        expect((asBase as _SinkScanner).events, equals(['a', 'b']));
      },
    );
  });

  group('Scanner.onUnmatched', () {
    test('default throws SourceSpanFormatException with exact span', () {
      final url = Uri.parse('file:///bad.txt');
      final scanner = _PullTestScanner('123\n  @foo', sourceUrl: url);
      expect(scanner.scan()?.text, equals('123'));

      expect(
        scanner.scan,
        throwsA(
          isA<SourceSpanFormatException>()
              .having((e) => e, 'is FormatException', isA<FormatException>())
              .having(
                (e) => e.message,
                'message',
                equals('Unexpected character'),
              )
              .having((e) => e.offset, 'offset', equals(6))
              .having((e) => e.span?.text, 'span.text', equals('@'))
              .having(
                (e) => e.span?.start.offset,
                'span.start.offset',
                equals(6),
              )
              .having((e) => e.span?.end.offset, 'span.end.offset', equals(7))
              .having((e) => e.span?.sourceUrl, 'span.sourceUrl', equals(url))
              .having((e) => e.span?.start.line, 'span.start.line', equals(1))
              .having(
                (e) => e.span?.start.column,
                'span.start.column',
                equals(2),
              ),
        ),
      );
    });

    test('subclass overriding onUnmatched throws custom exception', () {
      final url = Uri.parse('file:///custom.txt');
      final scanner = _CustomUnmatchedScanner('abc \$', sourceUrl: url);
      expect(scanner.scan()?.text, equals('abc'));
      expect(
        scanner.scan,
        throwsA(
          isA<_CustomUnmatchedException>()
              .having((e) => e.span.text, 'span.text', equals(r'$'))
              .having((e) => e.span.start.offset, 'offset', equals(4))
              .having((e) => e.span.sourceUrl, 'sourceUrl', equals(url)),
        ),
      );
    });

    test('catch-all rule avoids onUnmatched', () {
      final scanner = _CatchAllScanner('@#\n');
      final chars = <String>[];
      for (var ch = scanner.scan(); ch != null; ch = scanner.scan()) {
        chars.add(ch);
      }
      expect(chars, equals(['@', '#', '\n']));
    });
  });

  group('Scanner.parseIntCapture 64-bit boundaries', () {
    test('parses valid 64-bit decimal and hex values', () {
      final validCases = <(String, int)>[
        ('0', 0),
        ('-0', 0),
        ('+0', 0),
        ('9223372036854775807', 9223372036854775807),
        ('+9223372036854775807', 9223372036854775807),
        ('-9223372036854775808', -9223372036854775808),
        ('0x7FFFFFFFFFFFFFFF', 9223372036854775807),
        ('0x8000000000000000', -9223372036854775808),
        ('0xFFFFFFFFFFFFFFFF', -1),
        ('+0x8000000000000000', -9223372036854775808),
        ('-0x8000000000000000', -9223372036854775808),
      ];

      for (final (text, expected) in validCases) {
        final scanner = _PullTestScanner(text);
        expect(
          scanner.parseCapture(text, 0, text.length),
          equals(expected),
          reason: 'input=$text',
        );
      }
    });

    test(
      'wraps 64-bit overflow and invalid text in SourceSpanFormatException',
      () {
        final url = Uri.parse('file:///nums.txt');
        final overflowCases = <String>[
          '9223372036854775808',
          '+9223372036854775808',
          '-9223372036854775809',
          '0x10000000000000000',
          '-0x8000000000000001',
          '999999999999999999999999999',
          'abc',
          '',
        ];

        for (final bad in overflowCases) {
          final src = 'line0\n  $bad trailing';
          final start = 8;
          final end = start + bad.length;
          final scanner = _PullTestScanner(src, sourceUrl: url);

          expect(
            () => scanner.parseCapture(bad, start, end),
            throwsA(
              isA<SourceSpanFormatException>()
                  .having((e) => e.message, 'message', isNotEmpty)
                  .having((e) => e.offset, 'offset', equals(start))
                  .having((e) => e.span?.start.offset, 'start', equals(start))
                  .having((e) => e.span?.end.offset, 'end', equals(end))
                  .having((e) => e.span?.text, 'text', equals(bad))
                  .having((e) => e.span?.sourceUrl, 'sourceUrl', equals(url))
                  .having((e) => e.span?.start.line, 'line', equals(1))
                  .having((e) => e.span?.start.column, 'column', equals(2)),
            ),
            reason: 'bad="$bad"',
          );
        }
      },
    );
  });
}
