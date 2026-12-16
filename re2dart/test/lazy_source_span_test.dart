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

void main() {
  group('Zero-scan and zero-allocation laziness proof', () {
    test('debugHasComputedLineStarts rejects non-lazy SourceFile', () {
      final eager = SourceFile.fromString('a\nb');
      expect(
        () => debugHasComputedLineStarts(eager),
        throwsArgumentError,
      );
    });

    test('offset-only operations never materialize line starts', () {
      const text = 'line0\nline1\r\nline2\rline3';
      final url = Uri.parse('file:///lazy.txt');
      final file = createLazySourceFile(text, url: url);

      expect(debugHasComputedLineStarts(file), isFalse);
      expect(file.url, equals(url));
      expect(file.length, equals(text.length));
      expect(file.codeUnits, equals(text.codeUnits));
      expect(file.getText(0, 5), equals('line0'));
      expect(file.getText(6), equals('line1\r\nline2\rline3'));

      final loc1 = file.location(2);
      final loc2 = file.location(8);
      expect(loc1.offset, equals(2));
      expect(loc1.sourceUrl, equals(url));
      expect(loc1.distance(loc2), equals(6));
      expect(loc1.compareTo(loc2), isNegative);
      expect(loc1 == file.location(2), isTrue);
      expect(loc1.hashCode, equals(file.location(2).hashCode));
      final pt = loc1.pointSpan();
      expect(pt.length, equals(0));
      expect(pt.start.offset, equals(2));
      expect(pt.end.offset, equals(2));

      final s1 = file.span(1, 5);
      final s2 = file.span(4, 10);
      expect(s1.length, equals(4));
      expect(s1.text, equals('ine0'));
      expect(s1.sourceUrl, equals(url));
      expect(s1.start.offset, equals(1));
      expect(s1.end.offset, equals(5));
      expect(s1.compareTo(s2), isNegative);
      expect(s1 == file.span(1, 5), isTrue);
      expect(s1.hashCode, equals(file.span(1, 5).hashCode));

      final expanded = s1.expand(s2);
      expect(expanded.start.offset, equals(1));
      expect(expanded.end.offset, equals(10));

      final united = s1.union(s2);
      expect(united.start.offset, equals(1));
      expect(united.end.offset, equals(10));

      // Union with plain SourceSpan also stays lazy.
      final plain = SourceSpan(
        SourceLocation(4, sourceUrl: url),
        SourceLocation(7, sourceUrl: url),
        text.substring(4, 7),
      );
      final unitedPlain = s1.union(plain);
      expect(unitedPlain.start.offset, equals(1));
      expect(unitedPlain.end.offset, equals(7));

      // Union with eager FileSpan stays lazy on the lazy file.
      final eagerSpan = SourceFile.fromString(text, url: url).span(4, 8);
      final unitedEager = s1.union(eagerSpan);
      expect(unitedEager.start.offset, equals(1));
      expect(unitedEager.end.offset, equals(8));

      // Statically typed FileSpan.subspan stays lazy.
      final sub = s2.subspan(1, 3);
      expect(sub.start.offset, equals(5));
      expect(sub.end.offset, equals(7));

      // SourceSpanFormatException.offset stays lazy.
      final ex = SourceSpanFormatException('boom', s1);
      expect(ex.offset, equals(1));

      // Out-of-bounds lower/upper checks before materialization stay lazy.
      expect(() => file.span(-1, 0), throwsRangeError);
      expect(() => file.span(0, text.length + 1), throwsRangeError);
      expect(() => file.span(5, 2), throwsArgumentError);
      expect(() => file.location(-1), throwsRangeError);
      expect(() => file.location(text.length + 1), throwsRangeError);
      expect(() => file.getLine(-1), throwsRangeError);
      expect(() => file.getLine(text.length + 1), throwsRangeError);
      expect(() => file.getColumn(-1), throwsRangeError);
      expect(() => file.getColumn(text.length + 1), throwsRangeError);
      expect(() => file.getColumn(0, line: -1), throwsRangeError);
      expect(() => file.getOffset(-1), throwsRangeError);

      // Still zero newline scans after all of the above!
      expect(debugHasComputedLineStarts(file), isFalse);
    });

    test(
      'getColumn with negative line throws RangeError without materializing',
      () {
        final file = createLazySourceFile('line0\nline1\nline2');
        expect(() => file.getColumn(0, line: -1), throwsRangeError);
        expect(debugHasComputedLineStarts(file), isFalse);
      },
    );

    test('each line/column/context API triggers lazy materialization', () {
      const text = 'abc\ndef\nghi';
      final url = Uri.parse('file:///triggers.txt');

      final triggers = <String, void Function(SourceFile)>{
        'lines': (f) => f.lines,
        'getLine': (f) => f.getLine(4),
        'getColumn': (f) => f.getColumn(4),
        'getOffset': (f) => f.getOffset(1, 0),
        'location.line': (f) => f.location(4).line,
        'location.column': (f) => f.location(4).column,
        'location.toolString': (f) => f.location(4).toolString,
        'span.context': (f) => f.span(4, 7).context,
        'span.message': (f) => f.span(4, 7).message('err'),
        'span.highlight': (f) => f.span(4, 7).highlight(),
        'span.messageMultiple': (f) =>
            f.span(4, 7).messageMultiple('err', 'a', {
              f.span(0, 3): 'b',
            }),
        'span.highlightMultiple': (f) => f.span(4, 7).highlightMultiple('a', {
          f.span(0, 3): 'b',
        }),
      };

      for (final entry in triggers.entries) {
        final f = createLazySourceFile(text, url: url);
        expect(
          debugHasComputedLineStarts(f),
          isFalse,
          reason: '${entry.key} before',
        );
        entry.value(f);
        expect(
          debugHasComputedLineStarts(f),
          isTrue,
          reason: '${entry.key} after',
        );
      }
    });

    test('O(1) black-box scale check on 10 MB / 5M-newline input', () {
      final huge = 'a\n' * 5000000;
      final sw = Stopwatch()..start();
      for (var i = 0; i < 50; i++) {
        final file = createLazySourceFile(huge);
        final a = file.span(100, 200);
        final b = file.span(150, 300);
        final c = a.expand(b);
        final d = a.union(b);
        final e = c.subspan(10, 50);
        expect(file.length, equals(10000000));
        expect(a.start.offset, equals(100));
        expect(d.end.offset, equals(300));
        expect(e.length, equals(40));
        expect(file.getText(0, 4), equals('a\na\n'));
        expect(a.compareTo(b), isNegative);
        expect(c == d, isTrue);
        expect(c.hashCode, equals(d.hashCode));
        expect(debugHasComputedLineStarts(file), isFalse);
      }
      sw.stop();
      expect(
        sw.elapsedMilliseconds,
        lessThan(2000),
        reason: '50 lazy files over 10 MB took ${sw.elapsedMilliseconds}ms',
      );
    });
  });

  group('Exhaustive differential parity vs SourceFile.fromString', () {
    final corpus = <String>[
      '',
      'a',
      'abc',
      '\n',
      '\r',
      '\r\n',
      '\r\r\n',
      '\n\r',
      'abc\ndef',
      'abc\ndef\n',
      'a\r\nb',
      'a\nb\r\nc\rd',
      'a\r\n',
      'a\r',
      'αβγ\n日本語',
      '😀\nb',
      '😀\r\n🚀\n',
      '\uD83D\n\uDE00',
      'a\u2028b\u2029c',
    ];

    final urls = <Uri?>[null, Uri.parse('file:///a.txt')];

    test('lines, codeUnits, getText, getLine, getColumn, getOffset parity', () {
      for (final url in urls) {
        for (final input in corpus) {
          final lazy = createLazySourceFile(input, url: url);
          final eager = SourceFile.fromString(input, url: url);

          expect(lazy.url, equals(eager.url));
          expect(lazy.length, equals(eager.length));
          expect(lazy.codeUnits, equals(eager.codeUnits));
          expect(lazy.lines, equals(eager.lines), reason: 'input=$input');

          for (var offset = 0; offset <= input.length; offset++) {
            final line = lazy.getLine(offset);
            expect(
              line,
              equals(eager.getLine(offset)),
              reason: 'getLine($offset) on "$input"',
            );
            expect(
              lazy.getColumn(offset),
              equals(eager.getColumn(offset)),
              reason: 'getColumn($offset) on "$input"',
            );

            // Test getColumn with EVERY valid line (including earlier lines).
            for (var l = 0; l <= line; l++) {
              expect(
                lazy.getColumn(offset, line: l),
                equals(eager.getColumn(offset, line: l)),
                reason: 'getColumn($offset, line: $l) on "$input"',
              );
            }
            // Test getColumn with later lines (must throw RangeError on both).
            for (var l = line + 1; l < eager.lines; l++) {
              expect(
                () => lazy.getColumn(offset, line: l),
                throwsRangeError,
              );
              expect(
                () => eager.getColumn(offset, line: l),
                throwsRangeError,
              );
            }

            final lazyLoc = lazy.location(offset);
            final eagerLoc = eager.location(offset);
            expect(lazyLoc.offset, equals(eagerLoc.offset));
            expect(lazyLoc.line, equals(eagerLoc.line));
            expect(lazyLoc.column, equals(eagerLoc.column));
            expect(lazyLoc.sourceUrl, equals(eagerLoc.sourceUrl));
            expect(lazyLoc.toolString, equals(eagerLoc.toolString));
            expect(lazyLoc == eagerLoc, isTrue);
            expect(eagerLoc == lazyLoc, isTrue);
            expect(lazyLoc.hashCode, equals(eagerLoc.hashCode));
          }

          for (var line = 0; line < eager.lines; line++) {
            expect(lazy.getOffset(line), equals(eager.getOffset(line)));
            final lineStart = eager.getOffset(line);
            final maxCol = line + 1 < eager.lines
                ? eager.getOffset(line + 1) - lineStart - 1
                : input.length - lineStart;
            for (var col = 0; col <= maxCol; col++) {
              expect(
                lazy.getOffset(line, col),
                equals(eager.getOffset(line, col)),
                reason: 'getOffset($line, $col) on "$input"',
              );
            }
            expect(
              () => lazy.getOffset(line, maxCol + 1),
              throwsRangeError,
            );
            expect(
              () => eager.getOffset(line, maxCol + 1),
              throwsRangeError,
            );
          }
        }
      }
    });

    test(
      'all (start, end) span pairs match context, highlight, message, hashCode',
      () {
        for (final url in urls) {
          for (final input in corpus) {
            final lazy = createLazySourceFile(input, url: url);
            final eager = SourceFile.fromString(input, url: url);

            for (var start = 0; start <= input.length; start++) {
              for (var end = start; end <= input.length; end++) {
                final ls = lazy.span(start, end);
                final es = eager.span(start, end);

                expect(ls.length, equals(es.length));
                expect(ls.text, equals(es.text));
                expect(ls.sourceUrl, equals(es.sourceUrl));
                expect(
                  ls.context,
                  equals(es.context),
                  reason: 'context($start, $end) on "$input"',
                );
                // Upstream package:source_span 1.10.2's
                // Highlighter._normalizeEndOfLine omits `start.column` when
                // computing `end.column` for a single-line span ending in a
                // standalone CR (`\r`), throwing RangeError when
                // `text.length - 1 < start.column` (e.g. `'a\r'.span(1, 2)`).
                // Verify both eager and lazy throw RangeError on those exact
                // spans and produce identical strings on every other span.
                final isUpstreamCrHighlightBug =
                    es.end.column == 0 &&
                    es.end.line == es.start.line + 1 &&
                    !es.context.endsWith('\n') &&
                    es.text.endsWith('\r') &&
                    es.text.length - 1 < es.start.column;
                if (isUpstreamCrHighlightBug) {
                  expect(
                    es.highlight,
                    throwsRangeError,
                    reason: 'eager highlight($start, $end) on "$input"',
                  );
                  expect(
                    ls.highlight,
                    throwsRangeError,
                    reason: 'lazy highlight($start, $end) on "$input"',
                  );
                  expect(
                    () => es.message('oops'),
                    throwsRangeError,
                    reason: 'eager message($start, $end) on "$input"',
                  );
                  expect(
                    () => ls.message('oops'),
                    throwsRangeError,
                    reason: 'lazy message($start, $end) on "$input"',
                  );
                } else {
                  expect(
                    ls.highlight(),
                    equals(es.highlight()),
                    reason: 'highlight($start, $end) on "$input"',
                  );
                  expect(
                    ls.message('oops'),
                    equals(es.message('oops')),
                    reason: 'message($start, $end) on "$input"',
                  );
                }
                expect(ls == es, isTrue);
                expect(es == ls, isTrue);
                expect(ls.hashCode, equals(es.hashCode));
                expect(ls.compareTo(es), equals(0));
              }
            }
          }
        }
      },
    );

    test(
      'messageMultiple and highlightMultiple parity (including mixed spans)',
      () {
        const input = 'first line\nsecond line\nthird line\n';
        final url = Uri.parse('file:///multi.dart');
        final lazy = createLazySourceFile(input, url: url);
        final eager = SourceFile.fromString(input, url: url);

        final lPrimary = lazy.span(0, 5);
        final lSecondary = lazy.span(11, 17);
        final ePrimary = eager.span(0, 5);
        final eSecondary = eager.span(11, 17);

        expect(
          lPrimary.highlightMultiple('first', {lSecondary: 'second'}),
          equals(ePrimary.highlightMultiple('first', {eSecondary: 'second'})),
        );
        expect(
          lPrimary.messageMultiple('conflict', 'first', {lSecondary: 'second'}),
          equals(
            ePrimary.messageMultiple('conflict', 'first', {
              eSecondary: 'second',
            }),
          ),
        );
        // Mixed lazy primary + eager secondary.
        expect(
          lPrimary.messageMultiple('conflict', 'first', {eSecondary: 'second'}),
          equals(
            ePrimary.messageMultiple('conflict', 'first', {
              eSecondary: 'second',
            }),
          ),
        );
      },
    );
  });

  group('Monotonic _cachedLine fast path and random jumps', () {
    test(
      '100,000-line forward, same-line, +1, +50, backward, reverse sweeps',
      () {
        const lineCount = 100000;
        // Each line is 'xxxx\n' (5 code units), plus trailing empty last line.
        final text = 'xxxx\n' * lineCount;
        final file = createLazySourceFile(text);

        // Forward sweep hitting same-line and +1 line fast paths.
        for (var line = 0; line < lineCount; line += 1) {
          final start = line * 5;
          expect(file.getLine(start), equals(line));
          expect(file.getLine(start + 2), equals(line));
          expect(file.getLine(start + 4), equals(line));
        }
        // Last offset (EOF on trailing empty line).
        expect(file.getLine(text.length), equals(lineCount));

        // Large forward jumps (+50 lines).
        expect(file.getLine(0), equals(0));
        for (var line = 0; line < lineCount; line += 50) {
          expect(file.getLine(line * 5 + 3), equals(line));
        }

        // Backward jump to 0 and reverse sweep.
        expect(file.getLine(0), equals(0));
        for (var line = lineCount - 1; line >= 0; line -= 73) {
          expect(file.getLine(line * 5 + 1), equals(line));
          expect(file.getColumn(line * 5 + 1), equals(1));
        }
      },
    );
  });

  group('expand, union, subspan, compareTo, and error parity', () {
    test('expand, union, and subspan behavior', () {
      const text = '0123456789';
      final urlA = Uri.parse('file:///a.txt');
      final urlB = Uri.parse('file:///b.txt');
      final fileA = createLazySourceFile(text, url: urlA);
      final fileB = createLazySourceFile(text, url: urlB);

      final s1 = fileA.span(2, 5); // '234'
      final s2 = fileA.span(4, 8); // '4567' (overlapping)
      final s3 = fileA.span(5, 7); // '56' (adjacent to s1)
      final s4 = fileA.span(7, 9); // '78' (disjoint from s1)
      final sOther = fileB.span(2, 5);

      // Overlapping expand & union.
      expect(s1.expand(s2), equals(fileA.span(2, 8)));
      expect(s2.expand(s1), equals(fileA.span(2, 8)));
      expect(s1.union(s2), equals(fileA.span(2, 8)));
      expect(s2.union(s1), equals(fileA.span(2, 8)));

      // Adjacent expand & union.
      expect(s1.expand(s3), equals(fileA.span(2, 7)));
      expect(s1.union(s3), equals(fileA.span(2, 7)));
      expect(s3.union(s1), equals(fileA.span(2, 7)));

      // Identical expand & union.
      expect(s1.expand(s1), equals(s1));
      expect(s1.union(s1), equals(s1));

      // Disjoint: expand succeeds, union throws ArgumentError.
      expect(s1.expand(s4), equals(fileA.span(2, 9)));
      expect(s4.expand(s1), equals(fileA.span(2, 9)));
      expect(() => s1.union(s4), throwsArgumentError);
      expect(() => s4.union(s1), throwsArgumentError);

      // Mismatched URLs throw ArgumentError.
      expect(() => s1.compareTo(sOther), throwsArgumentError);
      expect(() => s1.expand(sOther), throwsArgumentError);
      expect(() => s1.union(sOther), throwsArgumentError);

      // subspan cases.
      expect(identical(s2.subspan(0), s2), isTrue);
      expect(identical(s2.subspan(0, s2.length), s2), isTrue);
      expect(s2.subspan(1, 3), equals(fileA.span(5, 7)));
      expect(s2.subspan(2, 2), equals(fileA.span(6, 6)));
      expect(() => s2.subspan(-1), throwsRangeError);
      expect(() => s2.subspan(0, 5), throwsRangeError);
      expect(() => s2.subspan(3, 2), throwsRangeError);
    });

    test('validation order and error types match SourceFile.fromString', () {
      const text = 'ab\ncd';
      final lazy = createLazySourceFile(text);
      final eager = SourceFile.fromString(text);

      // end < start throws ArgumentError before checking bounds.
      expect(() => lazy.span(2, 1), throwsArgumentError);
      expect(() => eager.span(2, 1), throwsArgumentError);
      expect(() => lazy.span(-1, -2), throwsArgumentError);
      expect(() => eager.span(-1, -2), throwsArgumentError);

      // Out-of-bounds throw RangeError.
      expect(() => lazy.span(-1, 0), throwsRangeError);
      expect(() => eager.span(-1, 0), throwsRangeError);
      expect(() => lazy.span(0, text.length + 1), throwsRangeError);
      expect(() => eager.span(0, text.length + 1), throwsRangeError);
      expect(() => lazy.location(-1), throwsRangeError);
      expect(() => eager.location(-1), throwsRangeError);
      expect(() => lazy.location(text.length + 1), throwsRangeError);
      expect(() => eager.location(text.length + 1), throwsRangeError);
      expect(() => lazy.getLine(-1), throwsRangeError);
      expect(() => lazy.getLine(text.length + 1), throwsRangeError);
      expect(() => lazy.getColumn(-1), throwsRangeError);
      expect(() => lazy.getColumn(text.length + 1), throwsRangeError);
      expect(() => lazy.getColumn(0, line: -1), throwsRangeError);
      expect(() => lazy.getColumn(0, line: 2), throwsRangeError);
      expect(() => lazy.getColumn(0, line: 1), throwsRangeError);
      expect(() => lazy.getOffset(-1), throwsRangeError);
      expect(() => lazy.getOffset(2), throwsRangeError);
      expect(() => lazy.getOffset(0, -1), throwsRangeError);
      expect(() => lazy.getOffset(0, 3), throwsRangeError);
      expect(() => lazy.getOffset(1, 3), throwsRangeError);
    });
  });
}
