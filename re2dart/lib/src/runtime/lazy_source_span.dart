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

const _lf = 0x0A;
const _cr = 0x0D;

/// Creates an O(1) lazy [SourceFile] that defers newline scanning and
/// line-table allocation until line, column, offset-by-line, or context
/// information is requested.
SourceFile createLazySourceFile(String source, {Uri? url}) =>
    _LazySourceFile(source, url: url);

/// Returns whether [file] has materialized its internal line-start table.
///
/// Exposed strictly for white-box unit testing of lazy materialization; not
/// re-exported from `package:re2dart/re2dart.dart`.
@visibleForTesting
bool debugHasComputedLineStarts(SourceFile file) {
  if (file is _LazySourceFile) {
    return file._lineStarts != null;
  }
  throw ArgumentError.value(file, 'file', 'Expected a lazy SourceFile');
}

final class _LazySourceFile implements SourceFile {
  _LazySourceFile(this.source, {this.url});

  final String source;

  @override
  final Uri? url;

  Int32List? _lineStarts;
  int _cachedLine = -1;

  @override
  int get length => source.length;

  @override
  List<int> get codeUnits => source.codeUnits;

  @override
  int get lines => _ensureLineStarts().length;

  Int32List _ensureLineStarts() {
    final existing = _lineStarts;
    if (existing != null) {
      return existing;
    }

    final text = source;
    final len = text.length;
    final starts = <int>[0];
    for (var i = 0; i < len; i++) {
      final c = text.codeUnitAt(i);
      if (c <= _cr) {
        if (c == _lf) {
          starts.add(i + 1);
        } else if (c == _cr) {
          final next = i + 1;
          if (next < len && text.codeUnitAt(next) == _lf) {
            i = next;
          }
          starts.add(i + 1);
        }
      }
    }
    return _lineStarts = Int32List.fromList(starts);
  }

  @override
  FileSpan span(int start, [int? end]) {
    end ??= length;
    return _LazySourceSpan(this, start, end);
  }

  @override
  FileLocation location(int offset) => _LazyFileLocation(this, offset);

  @override
  int getLine(int offset) {
    if (offset < 0) {
      throw RangeError('Offset may not be negative, was $offset.');
    } else if (offset > length) {
      throw RangeError(
        'Offset $offset must not be greater than the number '
        'of characters in the file, $length.',
      );
    }

    final lineStarts = _ensureLineStarts();
    final lastIndex = lineStarts.length - 1;
    if (offset >= lineStarts[lastIndex]) {
      return lastIndex;
    }

    final cached = _cachedLine;
    if (cached >= 0 && cached < lastIndex && offset >= lineStarts[cached]) {
      if (offset < lineStarts[cached + 1]) {
        return cached;
      }
      if (cached + 1 < lastIndex && offset < lineStarts[cached + 2]) {
        _cachedLine = cached + 1;
        return cached + 1;
      }
    }

    var min = 0;
    var max = lastIndex;
    while (min < max) {
      final half = min + ((max - min) ~/ 2);
      if (lineStarts[half] > offset) {
        max = half;
      } else {
        min = half + 1;
      }
    }
    _cachedLine = max - 1;
    return max - 1;
  }

  @override
  int getColumn(int offset, {int? line}) {
    if (offset < 0) {
      throw RangeError('Offset may not be negative, was $offset.');
    } else if (offset > length) {
      throw RangeError(
        'Offset $offset must not be greater than the number '
        'of characters in the file, $length.',
      );
    } else if (line != null && line < 0) {
      throw RangeError('Line may not be negative, was $line.');
    }

    final lineStarts = _ensureLineStarts();
    final int resolvedLine;
    if (line == null) {
      resolvedLine = getLine(offset);
    } else if (line >= lineStarts.length) {
      throw RangeError(
        'Line $line must be less than the number of '
        'lines in the file, ${lineStarts.length}.',
      );
    } else {
      resolvedLine = line;
    }

    final lineStart = lineStarts[resolvedLine];
    if (lineStart > offset) {
      throw RangeError('Line $resolvedLine comes after offset $offset.');
    }
    return offset - lineStart;
  }

  @override
  int getOffset(int line, [int? column]) {
    column ??= 0;
    if (line < 0) {
      throw RangeError('Line may not be negative, was $line.');
    }

    final lineStarts = _ensureLineStarts();
    if (line >= lineStarts.length) {
      throw RangeError(
        'Line $line must be less than the number of '
        'lines in the file, ${lineStarts.length}.',
      );
    } else if (column < 0) {
      throw RangeError('Column may not be negative, was $column.');
    }

    final result = lineStarts[line] + column;
    if (result > length ||
        (line + 1 < lineStarts.length && result >= lineStarts[line + 1])) {
      throw RangeError("Line $line doesn't have $column columns.");
    }
    return result;
  }

  @override
  String getText(int start, [int? end]) => source.substring(start, end);
}

final class _LazyFileLocation extends SourceLocationMixin
    implements FileLocation {
  _LazyFileLocation(this.file, this.offset) {
    if (offset < 0) {
      throw RangeError('Offset may not be negative, was $offset.');
    } else if (offset > file.length) {
      throw RangeError(
        'Offset $offset must not be greater than the number '
        'of characters in the file, ${file.length}.',
      );
    }
  }

  @override
  final _LazySourceFile file;

  @override
  final int offset;

  @override
  Uri? get sourceUrl => file.url;

  @override
  int get line => file.getLine(offset);

  @override
  int get column => file.getColumn(offset);

  @override
  FileSpan pointSpan() => _LazySourceSpan(file, offset, offset);
}

final class _LazySourceSpan extends SourceSpanMixin implements FileSpan {
  _LazySourceSpan(this._file, this._start, this._end) {
    if (_end < _start) {
      throw ArgumentError('End $_end must come after start $_start.');
    } else if (_end > _file.length) {
      throw RangeError(
        'End $_end must not be greater than the number '
        'of characters in the file, ${_file.length}.',
      );
    } else if (_start < 0) {
      throw RangeError('Start may not be negative, was $_start.');
    }
  }

  final _LazySourceFile _file;
  final int _start;
  final int _end;

  @override
  SourceFile get file => _file;

  @override
  Uri? get sourceUrl => _file.url;

  @override
  int get length => _end - _start;

  @override
  FileLocation get start => _LazyFileLocation(_file, _start);

  @override
  FileLocation get end => _LazyFileLocation(_file, _end);

  @override
  String get text => _file.getText(_start, _end);

  @override
  String get context {
    final endLine = _file.getLine(_end);
    final endColumn = _file.getColumn(_end, line: endLine);

    final int endOffset;
    if (endColumn == 0 && endLine != 0) {
      if (length == 0) {
        return endLine == _file.lines - 1
            ? ''
            : _file.getText(
                _file.getOffset(endLine),
                _file.getOffset(endLine + 1),
              );
      }
      endOffset = _end;
    } else if (endLine == _file.lines - 1) {
      endOffset = _file.length;
    } else {
      endOffset = _file.getOffset(endLine + 1);
    }

    return _file.getText(_file.getOffset(_file.getLine(_start)), endOffset);
  }

  @override
  int compareTo(SourceSpan other) {
    if (sourceUrl != other.sourceUrl) {
      throw ArgumentError(
        'Source URLs "$sourceUrl" and "${other.sourceUrl}" don\'t match.',
      );
    }
    final int otherStart;
    final int otherEnd;
    if (other is _LazySourceSpan) {
      otherStart = other._start;
      otherEnd = other._end;
    } else {
      otherStart = other.start.offset;
      otherEnd = other.end.offset;
    }
    final result = _start.compareTo(otherStart);
    return result == 0 ? _end.compareTo(otherEnd) : result;
  }

  @override
  SourceSpan union(SourceSpan other) {
    if (other is! FileSpan) {
      return super.union(other);
    }
    final span = expand(other);
    final int otherStart;
    final int otherEnd;
    if (other is _LazySourceSpan) {
      otherStart = other._start;
      otherEnd = other._end;
    } else {
      otherStart = other.start.offset;
      otherEnd = other.end.offset;
    }
    if (_start > otherEnd || otherStart > _end) {
      throw ArgumentError('Spans $this and $other are disjoint.');
    }
    return span;
  }

  @override
  FileSpan expand(FileSpan other) {
    if (sourceUrl != other.sourceUrl) {
      throw ArgumentError(
        'Source URLs "$sourceUrl" and "${other.sourceUrl}" don\'t match.',
      );
    }
    final int otherStart;
    final int otherEnd;
    if (other is _LazySourceSpan) {
      otherStart = other._start;
      otherEnd = other._end;
    } else {
      otherStart = other.start.offset;
      otherEnd = other.end.offset;
    }
    final minStart = _start < otherStart ? _start : otherStart;
    final maxEnd = _end > otherEnd ? _end : otherEnd;
    return _LazySourceSpan(_file, minStart, maxEnd);
  }

  FileSpan subspan(int start, [int? end]) {
    RangeError.checkValidRange(start, end, length);
    if (start == 0 && (end == null || end == length)) {
      return this;
    }
    return _file.span(_start + start, end == null ? _end : _start + end);
  }

  @override
  bool operator ==(Object other) {
    if (other is _LazySourceSpan) {
      return _start == other._start &&
          _end == other._end &&
          sourceUrl == other.sourceUrl;
    }
    if (other is SourceSpan) {
      return _start == other.start.offset &&
          _end == other.end.offset &&
          sourceUrl == other.sourceUrl;
    }
    return false;
  }

  @override
  int get hashCode => Object.hash(_start, _end, sourceUrl);
}
