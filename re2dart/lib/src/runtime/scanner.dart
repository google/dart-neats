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
import 'package:source_span/source_span.dart';

import 'lazy_source_span.dart';

/// Base class for generated lexical scanners producing tokens of type [T].
///
/// Subclasses declare `@ScanRule` / `@ScanRule.string` methods and a
/// redirecting factory to the generated `_$<Name>` implementation. Use
/// `Scanner<void>` for push/sink scanners whose rules all return `void`.
abstract class Scanner<T> {
  Scanner(this.source, {Uri? sourceUrl}) : _sourceUrl = sourceUrl;

  /// The full UTF-16 input string being scanned.
  final String source;
  final Uri? _sourceUrl;
  SourceFile? _file;

  /// Lazily created `_LazySourceFile` (O(1), zero newline scan until queried).
  SourceFile get file =>
      _file ??= createLazySourceFile(source, url: _sourceUrl);

  /// Current UTF-16 offset in [source], advanced by [scan].
  int position = 0;

  /// Start UTF-16 offset of the active match inside a `@ScanRule` action.
  int get matchStart => _matchStart;

  /// End UTF-16 offset (exclusive) of the active match inside a `@ScanRule`
  /// action.
  int get matchEnd => _matchEnd;

  int _matchStart = 0;
  int _matchEnd = 0;

  /// Full lazy span of the active match (`_LazySourceSpan`).
  FileSpan get match => file.span(_matchStart, _matchEnd);

  /// Updates [matchStart] and [matchEnd] for the active match.
  ///
  /// Invoked by generated `_$<Name>` subclasses before calling a rule action.
  @protected
  void setMatchRange(int start, int end) {
    assert(start >= 0 && start <= end && end <= source.length);
    _matchStart = start;
    _matchEnd = end;
  }

  /// Parses an `int` capture slice [text] located at UTF-16 offsets
  /// `[start, end)`, wrapping any [FormatException] (such as 64-bit signed
  /// integer overflow on Dart VM/Wasm) into a [SourceSpanFormatException]
  /// pointing at `file.span(start, end)`.
  @protected
  int parseIntCapture(String text, int start, int end) {
    try {
      return int.parse(text);
    } on FormatException catch (e) {
      throw SourceSpanFormatException(e.message, file.span(start, end));
    }
  }

  /// Advances [position] and returns the next [T], or `null` at EOF.
  ///
  /// When `T` is `void` (a push/sink scanner whose `@ScanRule` actions all
  /// return `void`), [scan] runs the full loop to EOF in one call.
  T? scan();

  /// Called when `position < source.length` and no `@ScanRule` rule matches.
  ///
  /// Defaults to throwing a [SourceSpanFormatException] pointing at the
  /// unmatched character; subclasses may override (to throw a custom error) or
  /// define a catch-all `@ScanRule('.', dotAll: true)` rule instead.
  Never onUnmatched(FileSpan span) =>
      throw SourceSpanFormatException('Unexpected character', span);
}
