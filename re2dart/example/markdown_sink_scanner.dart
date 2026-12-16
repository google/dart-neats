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

part 'markdown_sink_scanner.g.dart';

/// Sink receiving structural inline events from [MarkdownSinkScanner].
abstract interface class MarkdownEventSink {
  void onHeading(int level, String title);
  void onCodeSpan(String code);
  void onLink(String label, String href);
}

final class _CollectingSink implements MarkdownEventSink {
  final List<(int, String)> headings = <(int, String)>[];
  final List<String> codeSpans = <String>[];
  final List<(String, String)> links = <(String, String)>[];

  @override
  void onHeading(int level, String title) {
    headings.add((level, title.trim()));
  }

  @override
  void onCodeSpan(String code) {
    codeSpans.add(code);
  }

  @override
  void onLink(String label, String href) {
    links.add((label, href));
  }
}

/// Push/sink `Scanner<void>` compiled to compact 16-bit `ScannerMode.table`
/// tables with custom constructor parameter forwarding.
@ScannerConfig(mode: ScannerMode.table)
abstract class MarkdownSinkScanner extends Scanner<void> {
  factory MarkdownSinkScanner(
    String source,
    MarkdownEventSink sink, {
    Uri? sourceUrl,
  }) = _$MarkdownSinkScanner;

  MarkdownSinkScanner._(super.source, this.sink, {super.sourceUrl});

  /// Event sink receiving parsed Markdown constructs without token allocations.
  final MarkdownEventSink sink;

  @ScanRule(r'^(?<hashes>#{1,6})[ \t]+(?<title>[^\r\n]+)', multiLine: true)
  void _heading(String hashes, String title) {
    sink.onHeading(hashes.length, title);
  }

  @ScanRule(r'`(?<code>[^`\r\n]+)`')
  void _codeSpan(String code) {
    sink.onCodeSpan(code);
  }

  @ScanRule(r'\[(?<label>[^\]\r\n]+)\]\((?<href>[^)\s]+)\)')
  void _link(String label, String href) {
    sink.onLink(label, href);
  }

  @ScanRule(r'[^\r\n`\[#]+|[`\[#]|\r?\n')
  void _other() {}
}

void main() {
  const doc = '''
# re2dart Overview

Compile Dart `RegExp` rules with `Scanner<T>` and see [dart-neats](https://github.com/google/dart-neats).

## Table Mode

Use `ScannerMode.table` for compact web and mobile builds.
''';

  final sink = _CollectingSink();
  MarkdownSinkScanner(doc, sink, sourceUrl: Uri.parse('README.md')).scan();

  print('Headings: ${sink.headings}');
  print('Code spans: ${sink.codeSpans}');
  print('Links: ${sink.links}');

  if (sink.headings.length != 2 ||
      sink.headings[0] != (1, 're2dart Overview') ||
      sink.headings[1] != (2, 'Table Mode')) {
    throw StateError('Unexpected headings: ${sink.headings}');
  }
  if (sink.codeSpans.join('|') != 'RegExp|Scanner<T>|ScannerMode.table') {
    throw StateError('Unexpected code spans: ${sink.codeSpans}');
  }
  if (sink.links.length != 1 ||
      sink.links.single !=
          ('dart-neats', 'https://github.com/google/dart-neats')) {
    throw StateError('Unexpected links: ${sink.links}');
  }
}
