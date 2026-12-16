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

import 'dart:math';

import 'package:re2dart/compiler.dart';
import 'package:test/test.dart';

// ---------------------------------------------------------------------------
// Oracle Case Model & Core Differential Verification Contract
// ---------------------------------------------------------------------------

final class _OracleCase {
  const _OracleCase(
    this.pattern, {
    this.unicode = true,
    this.caseSensitive = true,
    this.multiLine = false,
    this.dotAll = false,
    this.extraInputs = const <String>[],
    this.domain = 'generated',
  });

  final String pattern;
  final bool unicode;
  final bool caseSensitive;
  final bool multiLine;
  final bool dotAll;
  final List<String> extraInputs;
  final String domain;

  int get flagMask =>
      (unicode ? 8 : 0) |
      (caseSensitive ? 4 : 0) |
      (multiLine ? 2 : 0) |
      (dotAll ? 1 : 0);

  String get key => '$pattern\x00$flagMask';
}

/// Shared cross-SDK safe (Unicode 16.0 & 17.0 identical) multi-script inputs.
const List<String> _sharedInputs = <String>[
  '',
  'abcdefgh0123456789',
  'aAaB_1-2.3/4:5',
  '  \t\r\nfoo\nbar\u2028baz\u2029',
  'aaaabbbbab',
  'ſKsKßẞᾀᾈ',
  'αΩΣςДжаА中あア',
  '😀🚀🔥👍𐐀𐐨𐐷𝄞𠀀',
  'a\uD83D\uDE00b\uD800c\uDC00d',
  '\uDC00\uD800\uD83D\uD83D\uDE00\uDE00',
  'https://user:p@ex.io:8080/a/b?k=1#f',
  '1.2.3-alpha.1+build.42',
  '{"k":"a\\n\\u0041","n":-1.5e+2}',
  '# H1 **b** `c` <div id="x">&amp;</div>',
];

void _verifyPatternAgainstDartRegExp(
  _OracleCase c, {
  required List<String> inputs,
}) {
  final compiled = compileScanner(
    <RuleSpec>[
      RuleSpec(
        'r0',
        RulePattern.regexp(
          c.pattern,
          caseSensitive: c.caseSensitive,
          multiLine: c.multiLine,
          dotAll: c.dotAll,
        ),
      ),
    ],
    unicode: c.unicode,
    matchPolicy: MatchPolicy.leftmostFirst,
    allowEmptyMatch: true,
    checkShadowing: false,
  );
  final ir = compiled.toIr();
  final re = RegExp(
    c.pattern,
    unicode: c.unicode,
    caseSensitive: c.caseSensitive,
    multiLine: c.multiLine,
    dotAll: c.dotAll,
  );
  final ruleMeta = ir.rules[0];
  final hasLookahead = ruleMeta.matchEndReg != null;

  for (final input in inputs) {
    for (var start = 0; start <= input.length; start++) {
      final expected = re.matchAsPrefix(input, start) as RegExpMatch?;
      final actual = interpretScannerIr(ir, input, start);

      if (expected == null) {
        if (actual != null) {
          fail(
            'Unexpected match for /${c.pattern}/ '
            '(u=${c.unicode}, cs=${c.caseSensitive}, m=${c.multiLine}, '
            's=${c.dotAll}) on ${_debugEscape(input)} @ $start: '
            'got (${actual.start}, ${actual.end}), expected null',
          );
        }
        continue;
      }

      if (actual == null) {
        fail(
          'Missed match for /${c.pattern}/ '
          '(u=${c.unicode}, cs=${c.caseSensitive}, m=${c.multiLine}, '
          's=${c.dotAll}) on ${_debugEscape(input)} @ $start: '
          'expected (${expected.start}, ${expected.end}), got null',
        );
      }

      expect(actual.ruleId, 0);
      expect(
        actual.start,
        expected.start,
        reason:
            'Start mismatch for /${c.pattern}/ on ${_debugEscape(input)} @ $start',
      );
      expect(
        actual.end,
        expected.end,
        reason:
            'End mismatch for /${c.pattern}/ on ${_debugEscape(input)} @ $start',
      );
      expect(actual.captures.length, expected.groupCount);
      expect(ruleMeta.captures.length, expected.groupCount);

      final maxCapEnd = hasLookahead ? input.length : actual.end;
      for (var g = 1; g <= expected.groupCount; g++) {
        final capMeta = ruleMeta.captures[g - 1];
        expect(capMeta.group, g);
        final expText = expected.group(g);
        final actSpan = actual.captures[g - 1];

        if (expText == null) {
          expect(
            actSpan,
            isNull,
            reason:
                'Group $g expected null for /${c.pattern}/ on '
                '${_debugEscape(input)} @ $start, got $actSpan',
          );
          if (capMeta.name != null) {
            expect(expected.namedGroup(capMeta.name!), isNull);
          }
          continue;
        }

        expect(
          actSpan,
          isNotNull,
          reason:
              'Group $g expected ${_debugEscape(expText)} for /${c.pattern}/ on '
              '${_debugEscape(input)} @ $start, got null',
        );
        final (capStart, capEnd) = actSpan!;
        expect(
          capStart,
          greaterThanOrEqualTo(actual.start),
          reason: 'Group $g start out of bounds for /${c.pattern}/',
        );
        expect(
          capStart,
          lessThanOrEqualTo(capEnd),
          reason: 'Group $g inverted span for /${c.pattern}/',
        );
        expect(
          capEnd,
          lessThanOrEqualTo(maxCapEnd),
          reason: 'Group $g end out of bounds for /${c.pattern}/',
        );

        final actText = input.substring(capStart, capEnd);
        expect(
          actText,
          expText,
          reason:
              'Group $g mismatch for /${c.pattern}/ on '
              '${_debugEscape(input)} @ $start',
        );
        if (capMeta.name != null) {
          expect(
            expected.namedGroup(capMeta.name!),
            actText,
            reason: 'Named group "${capMeta.name}" mismatch for /${c.pattern}/',
          );
        }
      }
    }
  }
}

String _debugEscape(String s) {
  final buf = StringBuffer("'");
  for (var i = 0; i < s.length; i++) {
    final cu = s.codeUnitAt(i);
    if (cu >= 0x20 && cu <= 0x7E) {
      buf.writeCharCode(cu);
    } else {
      buf.write('\\u${cu.toRadixString(16).padLeft(4, '0')}');
    }
  }
  buf.write("'");
  return buf.toString();
}

// ---------------------------------------------------------------------------
// Group 1: Real-World 7-Domain Corpus (~216 Distinct Patterns)
// ---------------------------------------------------------------------------

const List<String> _markdownInputs = <String>[
  '# Heading 1\n## Sub ##\n',
  'Title\n=====\nSub\n---\n',
  '```dart\nvoid main() {}\n```\n~~~sh\necho hi\n~~~',
  '***\n--- \n___\n',
  '> quote\n   > nested\n- [x] done\n12. item\n',
  '**bold** __strong__ *em* ~~strike~~ `code` ``a`b``',
  '[Dart](https://dart.dev "Lang") ![alt](img.png) <https://a.io>',
  '[ref]: https://example.com "Title"\n| a | b |\n| :--- | ---: |\n[^fn1]: note',
];

const List<String> _yamlInputs = <String>[
  '---\n%YAML 1.2\nkey: value\n...\n',
  '&anchor *alias !tag !!str !<tag:yaml.org,2002:str> # comment\n',
  '|2-\n  text\n>+\n  folded\n',
  '"hello\\n\\u0041" \'it\'\'s ok\' true FALSE yes off null ~',
  '0o755 0x1F_A0 -12.34e+5 .inf -.Inf .NaN',
  '2026-11-17T09:30:00.123Z 2026-01-02 12:00:00+02:00',
  '<<: *defaults\n[1, 2, {a: b}]\nname: foo\n',
];

const List<String> _htmlInputs = <String>[
  '<!DOCTYPE html><html lang="en"><head></head></html>',
  '<div id="main" class=\'a b\' data-x=42 disabled/>',
  '<!-- simple -- comment --><!-->text &amp; &#65; &#x1F600;',
  '<![CDATA[x < y && z]]><?xml version="1.0"?>',
  '<br><img src="a.png"><script>x<1</script><custom-el:v2></custom-el:v2>',
];

const List<String> _uriInputs = <String>[
  'https://user:pass@example.com:8080/a/b/c?x=1&y=2#frag',
  'http://192.168.0.255/index.html',
  'http://[2001:db8::1]:443/path%20encoded',
  'mailto:alice@example.org',
  'data:text/plain;base64,SGVsbG8=',
  'urn:isbn:0451450523',
  'xn--bcher-kva.example/foo/bar',
];

const List<String> _semverInputs = <String>[
  '0.0.4 1.2.3 10.20.30-alpha.1+build.42',
  'v2.0.0-rc.1+20261117',
  '^1.2.3 ~0.9.1 >=1.0.0 <=2.0.0-beta.1',
  '1.2.x 1.X * 1.2.3 - 2.3.4',
  '01.2.3 1.2 1.2.3-01',
];

const List<String> _jsonInputs = <String>[
  '{"a":1,"b":-2.5e-3,"c":[true,false,null]}',
  '"hello\\n\\t\\u0041\\uD83D\\uDE00"',
  '// line comment\n/* block * comment */\n{unquoted_key: 0xDEAD}',
  '/a/b~1c/d~0e/0 \$.store.book[0].title',
  '{"id":1}\n{"id":2}\n',
];

const List<String> _dartInputs = <String>[
  'class Foo_1 extends Bar { final x = 0xFF_00; }',
  '/// doc comment\n// line\n/* multi * line */',
  r"r'raw' 'esc\n' '''triple''end'''",
  'r"raw2" "esc\\t" """t2""end"""',
  r'const $a = 1_000.25_5e-2; "$a ${a + 1}"',
  'a?.b ??= c?..d >>>= 1 ~/= 2 => ...xs',
  '@override @pkg.Meta #!/usr/bin/env dart\nfoo(1)',
];

List<_OracleCase> _buildRealWorldCorpus() => <_OracleCase>[
  // --- Domain 1: Markdown (32 patterns) ---
  const _OracleCase(
    r'^(#{1,6})[ \t]+(.+?)(?:[ \t]+#+)?[ \t]*$',
    multiLine: true,
    domain: 'markdown',
    extraInputs: _markdownInputs,
  ),
  const _OracleCase(
    r'^ {0,3}(=+|-+)[ \t]*$',
    multiLine: true,
    domain: 'markdown',
    extraInputs: _markdownInputs,
  ),
  const _OracleCase(
    r'^ {0,3}(`{3,}|~{3,})([^`\n]*)$',
    multiLine: true,
    domain: 'markdown',
    extraInputs: _markdownInputs,
  ),
  const _OracleCase(
    r'^ {0,3}(?:(?:\*[ \t]*){3,}|(?:-[ \t]*){3,}|(?:_[ \t]*){3,})$',
    multiLine: true,
    domain: 'markdown',
    extraInputs: _markdownInputs,
  ),
  const _OracleCase(
    r'^ {0,3}> ?',
    multiLine: true,
    domain: 'markdown',
    extraInputs: _markdownInputs,
  ),
  const _OracleCase(
    r'^ {0,3}(?:[-+*]|(\d{1,9})([.)]))[ \t]+',
    multiLine: true,
    domain: 'markdown',
    extraInputs: _markdownInputs,
  ),
  const _OracleCase(
    r'^ {0,3}[-+*][ \t]+\[([ xX])\][ \t]+',
    multiLine: true,
    domain: 'markdown',
    extraInputs: _markdownInputs,
  ),
  const _OracleCase(
    r'`([^`\n]+)`',
    domain: 'markdown',
    extraInputs: _markdownInputs,
  ),
  const _OracleCase(
    r'``((?:[^`]|`[^`])+)``',
    domain: 'markdown',
    extraInputs: _markdownInputs,
  ),
  const _OracleCase(
    r'\*\*([^*\n]+)\*\*',
    domain: 'markdown',
    extraInputs: _markdownInputs,
  ),
  const _OracleCase(
    r'__([^_\n]+)__',
    domain: 'markdown',
    extraInputs: _markdownInputs,
  ),
  const _OracleCase(
    r'\*([^*\s](?:[^*\n]*[^*\s])?)\*',
    domain: 'markdown',
    extraInputs: _markdownInputs,
  ),
  const _OracleCase(
    r'~~([^~\n]+)~~',
    domain: 'markdown',
    extraInputs: _markdownInputs,
  ),
  const _OracleCase(
    r'\[([^\]]+)\]\(([^)\s]+)(?:[ \t]+"([^"]*)")?\)',
    domain: 'markdown',
    extraInputs: _markdownInputs,
  ),
  const _OracleCase(
    r'!\[([^\]]*)\]\(([^)\s]+)\)',
    domain: 'markdown',
    extraInputs: _markdownInputs,
  ),
  const _OracleCase(
    r'<([A-Za-z][A-Za-z0-9+.-]{1,31}:[^\s<>]*)>',
    domain: 'markdown',
    extraInputs: _markdownInputs,
  ),
  const _OracleCase(
    r'^ {0,3}\[([^\]]+)\]:[ \t]*(\S+)(?:[ \t]+"([^"]*)")?[ \t]*$',
    multiLine: true,
    domain: 'markdown',
    extraInputs: _markdownInputs,
  ),
  const _OracleCase(
    r'^\|?(?:[ \t]*:?-{1,}:?[ \t]*\|)+[ \t]*:?-{1,}:?[ \t]*\|?$',
    multiLine: true,
    domain: 'markdown',
    extraInputs: _markdownInputs,
  ),
  const _OracleCase(
    r'\\[!"#$%&()*+,\-./:;<=>?@\[\\\]^_`{|}~]',
    domain: 'markdown',
    extraInputs: _markdownInputs,
  ),
  const _OracleCase(
    r'(?:  +|\\)\r?\n',
    domain: 'markdown',
    extraInputs: _markdownInputs,
  ),
  const _OracleCase(
    r'\[\^([A-Za-z0-9_-]+)\]',
    domain: 'markdown',
    extraInputs: _markdownInputs,
  ),
  const _OracleCase(
    r'^\[\^([A-Za-z0-9_-]+)\]:[ \t]+(.+)$',
    multiLine: true,
    domain: 'markdown',
    extraInputs: _markdownInputs,
  ),
  const _OracleCase(
    r'^ {0,3}<(?:div|p|table|pre|script|style)(?:[ \t>]|$)',
    caseSensitive: false,
    multiLine: true,
    domain: 'markdown',
    extraInputs: _markdownInputs,
  ),
  const _OracleCase(
    r'\[([^\]]+)\]\[([^\]]*)\]',
    domain: 'markdown',
    extraInputs: _markdownInputs,
  ),
  const _OracleCase(
    r'^[ \t]*$',
    multiLine: true,
    domain: 'markdown',
    extraInputs: _markdownInputs,
  ),
  const _OracleCase(
    r'^ {4}(.*)$',
    multiLine: true,
    domain: 'markdown',
    extraInputs: _markdownInputs,
  ),
  const _OracleCase(
    r':([a-z0-9_+-]+):',
    domain: 'markdown',
    extraInputs: _markdownInputs,
  ),
  const _OracleCase(
    r'(?:https?|ftp)://[^\s<>]+',
    domain: 'markdown',
    extraInputs: _markdownInputs,
  ),
  const _OracleCase(
    r'<([A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,})>',
    domain: 'markdown',
    extraInputs: _markdownInputs,
  ),
  const _OracleCase(
    r'^\|(?:[^|\n]+\|)+$',
    multiLine: true,
    domain: 'markdown',
    extraInputs: _markdownInputs,
  ),
  const _OracleCase(
    r'(#{1,6})(?=[ \t])',
    domain: 'markdown',
    extraInputs: _markdownInputs,
  ),
  const _OracleCase(
    r'[^*_`~\[\\<!\r\n]+',
    domain: 'markdown',
    extraInputs: _markdownInputs,
  ),

  // --- Domain 2: YAML (30 patterns) ---
  const _OracleCase(
    r'^---(?=[ \t\r\n]|$)',
    multiLine: true,
    domain: 'yaml',
    extraInputs: _yamlInputs,
  ),
  const _OracleCase(
    r'^\.\.\.(?=[ \t\r\n]|$)',
    multiLine: true,
    domain: 'yaml',
    extraInputs: _yamlInputs,
  ),
  const _OracleCase(
    r'&([^\s,\[\]{}]+)',
    domain: 'yaml',
    extraInputs: _yamlInputs,
  ),
  const _OracleCase(
    r'\*([^\s,\[\]{}]+)',
    domain: 'yaml',
    extraInputs: _yamlInputs,
  ),
  const _OracleCase(
    r'!(?:!|[\w-]*!)?[^\s,\[\]{}]+',
    domain: 'yaml',
    extraInputs: _yamlInputs,
  ),
  const _OracleCase(
    r'!<([^>\s]+)>',
    domain: 'yaml',
    extraInputs: _yamlInputs,
  ),
  const _OracleCase(
    r'#[^\r\n]*',
    domain: 'yaml',
    extraInputs: _yamlInputs,
  ),
  const _OracleCase(
    r'[|>]([1-9])?([-+])?',
    domain: 'yaml',
    extraInputs: _yamlInputs,
  ),
  const _OracleCase(
    r'"(?:[^"\\\r\n]|\\(?:["\\/bfnrtve0_NLP]|x[0-9A-Fa-f]{2}|u[0-9A-Fa-f]{4}|U[0-9A-Fa-f]{8}))*"',
    domain: 'yaml',
    extraInputs: _yamlInputs,
  ),
  const _OracleCase(
    r"'(?:[^']|'')*'",
    domain: 'yaml',
    extraInputs: _yamlInputs,
  ),
  const _OracleCase(
    r'(?:true|false|yes|no|on|off)\b',
    caseSensitive: false,
    domain: 'yaml',
    extraInputs: _yamlInputs,
  ),
  const _OracleCase(
    r'(?:~|null)\b',
    caseSensitive: false,
    domain: 'yaml',
    extraInputs: _yamlInputs,
  ),
  const _OracleCase(
    r'0o[0-7]+',
    domain: 'yaml',
    extraInputs: _yamlInputs,
  ),
  const _OracleCase(
    r'0x[0-9A-Fa-f_]+',
    domain: 'yaml',
    extraInputs: _yamlInputs,
  ),
  const _OracleCase(
    r'[-+]?(?:0|[1-9][0-9_]*)',
    domain: 'yaml',
    extraInputs: _yamlInputs,
  ),
  const _OracleCase(
    r'[-+]?(?:\.[0-9]+|[0-9]+(?:\.[0-9]*)?)(?:[eE][-+]?[0-9]+)?',
    domain: 'yaml',
    extraInputs: _yamlInputs,
  ),
  const _OracleCase(
    r'[-+]?\.(?:inf|Inf|INF)\b',
    domain: 'yaml',
    extraInputs: _yamlInputs,
  ),
  const _OracleCase(
    r'\.(?:nan|NaN|NAN)\b',
    domain: 'yaml',
    extraInputs: _yamlInputs,
  ),
  const _OracleCase(
    r'(\d{4})-(\d{2})-(\d{2})(?:[Tt ](\d{2}):(\d{2}):(\d{2})(?:\.(\d+))?(Z|[+-]\d{2}:\d{2})?)?',
    domain: 'yaml',
    extraInputs: _yamlInputs,
  ),
  const _OracleCase(
    r'[^:\r\n]+(?=:[ \t\r\n]|:$)',
    multiLine: true,
    domain: 'yaml',
    extraInputs: _yamlInputs,
  ),
  const _OracleCase(
    r'[\[\]{},?:]',
    domain: 'yaml',
    extraInputs: _yamlInputs,
  ),
  const _OracleCase(
    r'<<(?=[ \t]*:)',
    domain: 'yaml',
    extraInputs: _yamlInputs,
  ),
  const _OracleCase(
    r'^%YAML[ \t]+(\d+)\.(\d+)',
    multiLine: true,
    domain: 'yaml',
    extraInputs: _yamlInputs,
  ),
  const _OracleCase(
    r'^%TAG[ \t]+(![\w-]*!)[ \t]+(\S+)',
    multiLine: true,
    domain: 'yaml',
    extraInputs: _yamlInputs,
  ),
  const _OracleCase(
    r'^[ ]*(?=- )',
    multiLine: true,
    domain: 'yaml',
    extraInputs: _yamlInputs,
  ),
  const _OracleCase(
    r'^[ ]+',
    multiLine: true,
    domain: 'yaml',
    extraInputs: _yamlInputs,
  ),
  const _OracleCase(
    r'\r?\n',
    domain: 'yaml',
    extraInputs: _yamlInputs,
  ),
  const _OracleCase(
    r'0b[01_]+',
    domain: 'yaml',
    extraInputs: _yamlInputs,
  ),
  const _OracleCase(
    r'(?<key>[A-Za-z_][A-Za-z0-9_-]*)[ \t]*:[ \t]*(?<val>[^\r\n#]*)',
    domain: 'yaml',
    extraInputs: _yamlInputs,
  ),
  const _OracleCase(
    r'[^ \t\r\n#,\[\]{}:]+',
    domain: 'yaml',
    extraInputs: _yamlInputs,
  ),

  // --- Domain 3: HTML (30 patterns) ---
  const _OracleCase(
    r'<([A-Za-z][A-Za-z0-9:-]*)',
    domain: 'html',
    extraInputs: _htmlInputs,
  ),
  const _OracleCase(
    r'</([A-Za-z][A-Za-z0-9:-]*)[ \t\r\n]*>',
    domain: 'html',
    extraInputs: _htmlInputs,
  ),
  const _OracleCase(
    r'/>',
    domain: 'html',
    extraInputs: _htmlInputs,
  ),
  const _OracleCase(
    r'([A-Za-z_:][A-Za-z0-9_.:-]*)[ \t]*=[ \t]*"([^"]*)"',
    domain: 'html',
    extraInputs: _htmlInputs,
  ),
  const _OracleCase(
    r"([A-Za-z_:][A-Za-z0-9_.:-]*)[ \t]*=[ \t]*'([^']*)'",
    domain: 'html',
    extraInputs: _htmlInputs,
  ),
  const _OracleCase(
    '([A-Za-z_:][A-Za-z0-9_.:-]*)[ \\t]*=[ \\t]*([^\\s"\'=<>`]+)',
    domain: 'html',
    extraInputs: _htmlInputs,
  ),
  const _OracleCase(
    r'<!--(?:[^-]|-[^-]|--[^>])*-->',
    domain: 'html',
    extraInputs: _htmlInputs,
  ),
  const _OracleCase(
    r'<!DOCTYPE[ \t\r\n]+([A-Za-z]+)(?:[ \t\r\n]+[^>]+)?>',
    caseSensitive: false,
    domain: 'html',
    extraInputs: _htmlInputs,
  ),
  const _OracleCase(
    r'<!\[CDATA\[(?:[^\]]|\][^\]]|\]\][^>])*\]\]>',
    domain: 'html',
    extraInputs: _htmlInputs,
  ),
  const _OracleCase(
    r'&([A-Za-z][A-Za-z0-9]{1,31});',
    domain: 'html',
    extraInputs: _htmlInputs,
  ),
  const _OracleCase(
    r'&#([0-9]{1,7});',
    domain: 'html',
    extraInputs: _htmlInputs,
  ),
  const _OracleCase(
    r'&#[xX]([0-9A-Fa-f]{1,6});',
    domain: 'html',
    extraInputs: _htmlInputs,
  ),
  const _OracleCase(
    r'<\?([A-Za-z][A-Za-z0-9:-]*)(?:[^?]|\?[^>])*\?>',
    domain: 'html',
    extraInputs: _htmlInputs,
  ),
  const _OracleCase(
    r'<(?:area|base|br|col|embed|hr|img|input|link|meta|source|track|wbr)\b',
    caseSensitive: false,
    domain: 'html',
    extraInputs: _htmlInputs,
  ),
  const _OracleCase(
    r'<(?:script|style|title|textarea)\b',
    caseSensitive: false,
    domain: 'html',
    extraInputs: _htmlInputs,
  ),
  const _OracleCase(
    r'data-([a-z][a-z0-9-]*)',
    domain: 'html',
    extraInputs: _htmlInputs,
  ),
  const _OracleCase(
    r'aria-([a-z]+)',
    domain: 'html',
    extraInputs: _htmlInputs,
  ),
  const _OracleCase(
    r'class="([A-Za-z0-9 _-]+)"',
    domain: 'html',
    extraInputs: _htmlInputs,
  ),
  const _OracleCase(
    r'id="([A-Za-z][A-Za-z0-9_:-]*)"',
    domain: 'html',
    extraInputs: _htmlInputs,
  ),
  const _OracleCase(
    r'[^<&]+',
    domain: 'html',
    extraInputs: _htmlInputs,
  ),
  const _OracleCase(
    r'<([a-z]+-[a-z0-9-]+)',
    domain: 'html',
    extraInputs: _htmlInputs,
  ),
  const _OracleCase(
    r'\b(?:disabled|checked|selected|readonly|multiple|hidden)\b',
    caseSensitive: false,
    domain: 'html',
    extraInputs: _htmlInputs,
  ),
  const _OracleCase(
    r'href="([^"]*)"',
    caseSensitive: false,
    domain: 'html',
    extraInputs: _htmlInputs,
  ),
  const _OracleCase(
    r'src="([^"]*)"',
    caseSensitive: false,
    domain: 'html',
    extraInputs: _htmlInputs,
  ),
  const _OracleCase(
    r'xmlns(?::([A-Za-z_][A-Za-z0-9_.-]*))?="([^"]*)"',
    domain: 'html',
    extraInputs: _htmlInputs,
  ),
  const _OracleCase(
    r'<[A-Za-z][A-Za-z0-9-]*(?=[ \t\r\n/>])',
    domain: 'html',
    extraInputs: _htmlInputs,
  ),
  const _OracleCase(
    r'style="([^"]*)"',
    caseSensitive: false,
    domain: 'html',
    extraInputs: _htmlInputs,
  ),
  const _OracleCase(
    r'on[a-z]+="([^"]*)"',
    caseSensitive: false,
    domain: 'html',
    extraInputs: _htmlInputs,
  ),
  const _OracleCase(
    r'<!-->?',
    domain: 'html',
    extraInputs: _htmlInputs,
  ),
  const _OracleCase(
    r'[ \t\r\n\f]+',
    domain: 'html',
    extraInputs: _htmlInputs,
  ),

  // --- Domain 4: URI / RFC 3986 (30 patterns) ---
  const _OracleCase(
    r'^(?:(?<scheme>[A-Za-z][A-Za-z0-9+.-]*):)?(?://(?<authority>[^/?#]*))?(?<path>[^?#]*)(?:\?(?<query>[^#]*))?(?:#(?<frag>.*))?$',
    domain: 'uri',
    extraInputs: _uriInputs,
  ),
  const _OracleCase(
    r'([A-Za-z][A-Za-z0-9+.-]*):',
    domain: 'uri',
    extraInputs: _uriInputs,
  ),
  const _OracleCase(
    r'([A-Za-z0-9._~!$&()*+,;=:%-]+)@',
    domain: 'uri',
    extraInputs: _uriInputs,
  ),
  const _OracleCase(
    r'(?:25[0-5]|2[0-4]\d|1\d\d|[1-9]?\d)(?:\.(?:25[0-5]|2[0-4]\d|1\d\d|[1-9]?\d)){3}',
    domain: 'uri',
    extraInputs: _uriInputs,
  ),
  const _OracleCase(
    r'\[([0-9A-Fa-f:]+)\]',
    domain: 'uri',
    extraInputs: _uriInputs,
  ),
  const _OracleCase(
    r'(?:[0-9A-Fa-f]{1,4}:){7}[0-9A-Fa-f]{1,4}',
    domain: 'uri',
    extraInputs: _uriInputs,
  ),
  const _OracleCase(
    r'[0-9A-Fa-f]{1,4}(?::[0-9A-Fa-f]{1,4})*::(?:[0-9A-Fa-f]{1,4}(?::[0-9A-Fa-f]{1,4})*)?',
    domain: 'uri',
    extraInputs: _uriInputs,
  ),
  const _OracleCase(
    r':(\d{1,5})(?=[/?#]|$)',
    domain: 'uri',
    extraInputs: _uriInputs,
  ),
  const _OracleCase(
    r'%[0-9A-Fa-f]{2}',
    domain: 'uri',
    extraInputs: _uriInputs,
  ),
  const _OracleCase(
    r'(?:[A-Za-z0-9](?:[A-Za-z0-9-]{0,61}[A-Za-z0-9])?\.)+[A-Za-z]{2,}',
    domain: 'uri',
    extraInputs: _uriInputs,
  ),
  const _OracleCase(
    r'xn--[a-z0-9-]+',
    caseSensitive: false,
    domain: 'uri',
    extraInputs: _uriInputs,
  ),
  const _OracleCase(
    r'(?:/[A-Za-z0-9._~%!$&()*+,;=:@-]*)+',
    domain: 'uri',
    extraInputs: _uriInputs,
  ),
  const _OracleCase(
    r'/([A-Za-z0-9._~%-]+)',
    domain: 'uri',
    extraInputs: _uriInputs,
  ),
  const _OracleCase(
    r'([A-Za-z0-9._~%-]+)=([A-Za-z0-9._~%+-]*)',
    domain: 'uri',
    extraInputs: _uriInputs,
  ),
  const _OracleCase(
    r'\?([^#]*)',
    domain: 'uri',
    extraInputs: _uriInputs,
  ),
  const _OracleCase(
    r'#([A-Za-z0-9._~!$&()*+,;=:@/?%-]*)',
    domain: 'uri',
    extraInputs: _uriInputs,
  ),
  const _OracleCase(
    r'mailto:([^@/?#]+)@([^/?#]+)',
    caseSensitive: false,
    domain: 'uri',
    extraInputs: _uriInputs,
  ),
  const _OracleCase(
    r'data:([a-z]+/[a-z0-9.+-]+)?(?:;([a-z0-9=-]+))*(;base64)?,(.*)',
    caseSensitive: false,
    domain: 'uri',
    extraInputs: _uriInputs,
  ),
  const _OracleCase(
    r'urn:([A-Za-z0-9][A-Za-z0-9-]{0,31}):([A-Za-z0-9()+,.:=@;$_!*%-]+)',
    caseSensitive: false,
    domain: 'uri',
    extraInputs: _uriInputs,
  ),
  const _OracleCase(
    r'^(?:https?|ws|wss)://',
    caseSensitive: false,
    domain: 'uri',
    extraInputs: _uriInputs,
  ),
  const _OracleCase(
    r'file://(/[^?#]*)',
    caseSensitive: false,
    domain: 'uri',
    extraInputs: _uriInputs,
  ),
  const _OracleCase(
    r'(?:(?<user>[^:@/?#]+)(?::(?<pass>[^@/?#]*))?@)?(?<host>[^:/?#]+)(?::(?<port>\d+))?',
    domain: 'uri',
    extraInputs: _uriInputs,
  ),
  const _OracleCase(
    r'[A-Za-z0-9._~-]+',
    domain: 'uri',
    extraInputs: _uriInputs,
  ),
  const _OracleCase(
    r'[:/?#\[\]@]',
    domain: 'uri',
    extraInputs: _uriInputs,
  ),
  const _OracleCase(
    r"[!$&'()*+,;=]",
    domain: 'uri',
    extraInputs: _uriInputs,
  ),
  const _OracleCase(
    r'(?:[0-9A-Fa-f]{2}:){5}[0-9A-Fa-f]{2}',
    domain: 'uri',
    extraInputs: _uriInputs,
  ),
  const _OracleCase(
    r'//([^/?#]+)',
    domain: 'uri',
    extraInputs: _uriInputs,
  ),
  const _OracleCase(
    r'\.\.(?=/|$)',
    domain: 'uri',
    extraInputs: _uriInputs,
  ),
  const _OracleCase(
    r'\.(?=/|$)',
    domain: 'uri',
    extraInputs: _uriInputs,
  ),
  const _OracleCase(
    r'[A-Za-z][A-Za-z0-9+.-]*(?=://)',
    domain: 'uri',
    extraInputs: _uriInputs,
  ),

  // --- Domain 5: SemVer 2.0.0 (26 patterns) ---
  const _OracleCase(
    r'^(?<major>0|[1-9]\d*)\.(?<minor>0|[1-9]\d*)\.(?<patch>0|[1-9]\d*)(?:-(?<prerelease>(?:0|[1-9]\d*|\d*[A-Za-z-][0-9A-Za-z-]*)(?:\.(?:0|[1-9]\d*|\d*[A-Za-z-][0-9A-Za-z-]*))*))?(?:\+(?<build>[0-9A-Za-z-]+(?:\.[0-9A-Za-z-]+)*))?$',
    domain: 'semver',
    extraInputs: _semverInputs,
  ),
  const _OracleCase(
    r'(0|[1-9]\d*)\.(0|[1-9]\d*)\.(0|[1-9]\d*)',
    domain: 'semver',
    extraInputs: _semverInputs,
  ),
  const _OracleCase(
    r'[vV]?(0|[1-9]\d*)\.(0|[1-9]\d*)\.(0|[1-9]\d*)',
    domain: 'semver',
    extraInputs: _semverInputs,
  ),
  const _OracleCase(
    r'>=|<=|>|<|=|\^|~',
    domain: 'semver',
    extraInputs: _semverInputs,
  ),
  const _OracleCase(
    r'(\d+\.\d+\.\d+)[ \t]+-[ \t]+(\d+\.\d+\.\d+)',
    domain: 'semver',
    extraInputs: _semverInputs,
  ),
  const _OracleCase(
    r'(?:0|[1-9]\d*)\.(?:0|[1-9]\d*|[xX*])(?:\.(?:0|[1-9]\d*|[xX*]))?',
    domain: 'semver',
    extraInputs: _semverInputs,
  ),
  const _OracleCase(
    r'\^(\d+)\.(\d+)\.(\d+)(?:-([0-9A-Za-z.-]+))?',
    domain: 'semver',
    extraInputs: _semverInputs,
  ),
  const _OracleCase(
    r'~(\d+)\.(\d+)\.(\d+)',
    domain: 'semver',
    extraInputs: _semverInputs,
  ),
  const _OracleCase(
    r'-((?:0|[1-9]\d*|\d*[A-Za-z-][0-9A-Za-z-]*)(?:\.(?:0|[1-9]\d*|\d*[A-Za-z-][0-9A-Za-z-]*))*)',
    domain: 'semver',
    extraInputs: _semverInputs,
  ),
  const _OracleCase(
    r'\+([0-9A-Za-z-]+(?:\.[0-9A-Za-z-]+)*)',
    domain: 'semver',
    extraInputs: _semverInputs,
  ),
  const _OracleCase(
    r'0\d+',
    domain: 'semver',
    extraInputs: _semverInputs,
  ),
  const _OracleCase(
    r'(?:alpha|beta|rc|dev|pre)(?:\.\d+)?',
    caseSensitive: false,
    domain: 'semver',
    extraInputs: _semverInputs,
  ),
  const _OracleCase(
    r'(\d+)\.(\d+)(?:\.(\d+))?',
    domain: 'semver',
    extraInputs: _semverInputs,
  ),
  const _OracleCase(
    r'(>=|<=|>|<|=)?[ \t]*(\d+\.\d+\.\d+)',
    domain: 'semver',
    extraInputs: _semverInputs,
  ),
  const _OracleCase(
    r'(0|[1-9]\d*)\.(0|[1-9]\d*)\.(0|[1-9]\d*)(?=[ \t,]|$)',
    domain: 'semver',
    extraInputs: _semverInputs,
  ),
  const _OracleCase(
    r'\|\|',
    domain: 'semver',
    extraInputs: _semverInputs,
  ),
  const _OracleCase(
    r'any\b',
    caseSensitive: false,
    domain: 'semver',
    extraInputs: _semverInputs,
  ),
  const _OracleCase(
    r'[xX*]',
    domain: 'semver',
    extraInputs: _semverInputs,
  ),
  const _OracleCase(
    r'\b0\.0\.(0|[1-9]\d*)\b',
    domain: 'semver',
    extraInputs: _semverInputs,
  ),
  const _OracleCase(
    r'\b0\.([1-9]\d*)\.(0|[1-9]\d*)\b',
    domain: 'semver',
    extraInputs: _semverInputs,
  ),
  const _OracleCase(
    r'\b([1-9]\d*)\.(0|[1-9]\d*)\.(0|[1-9]\d*)\b',
    domain: 'semver',
    extraInputs: _semverInputs,
  ),
  const _OracleCase(
    r'(?<maj>\d+)\.(?<min>\d+)\.(?<pat>\d+)(?:-(?<pre>[0-9A-Za-z.-]+))?(?:\+(?<bld>[0-9A-Za-z.-]+))?',
    domain: 'semver',
    extraInputs: _semverInputs,
  ),
  const _OracleCase(
    r'(?:>=|>)\s*\d+\.\d+\.\d+\s+(?:<=|<)\s*\d+\.\d+\.\d+',
    domain: 'semver',
    extraInputs: _semverInputs,
  ),
  const _OracleCase(
    r'[0-9A-Za-z-]+(?=\.)',
    domain: 'semver',
    extraInputs: _semverInputs,
  ),
  const _OracleCase(
    r'v(?=\d+\.\d+)',
    caseSensitive: false,
    domain: 'semver',
    extraInputs: _semverInputs,
  ),
  const _OracleCase(
    r'\d{8}(?:\.\d+)?',
    domain: 'semver',
    extraInputs: _semverInputs,
  ),

  // --- Domain 6: JSON / JSON5 / JSON Pointer (30 patterns) ---
  const _OracleCase(
    r'"(?:[^"\\\x00-\x1F]|\\(?:["\\/bfnrt]|u[0-9A-Fa-f]{4}))*"',
    domain: 'json',
    extraInputs: _jsonInputs,
  ),
  const _OracleCase(
    r'-?(?:0|[1-9]\d*)(?:\.\d+)?(?:[eE][+-]?\d+)?',
    domain: 'json',
    extraInputs: _jsonInputs,
  ),
  const _OracleCase(
    r'-?(?:0|[1-9]\d*)',
    domain: 'json',
    extraInputs: _jsonInputs,
  ),
  const _OracleCase(
    r'\.\d+',
    domain: 'json',
    extraInputs: _jsonInputs,
  ),
  const _OracleCase(
    r'[eE][+-]?\d+',
    domain: 'json',
    extraInputs: _jsonInputs,
  ),
  const _OracleCase(
    r'\b(?:true|false|null)\b',
    domain: 'json',
    extraInputs: _jsonInputs,
  ),
  const _OracleCase(
    r'[ \t\r\n]+',
    domain: 'json',
    extraInputs: _jsonInputs,
  ),
  const _OracleCase(
    r'[{}\[\]:,]',
    domain: 'json',
    extraInputs: _jsonInputs,
  ),
  const _OracleCase(
    r'\\u[dD][89abAB][0-9A-Fa-f]{2}\\u[dD][c-fC-F][0-9A-Fa-f]{2}',
    domain: 'json',
    extraInputs: _jsonInputs,
  ),
  const _OracleCase(
    r'\\u([0-9A-Fa-f]{4})',
    domain: 'json',
    extraInputs: _jsonInputs,
  ),
  const _OracleCase(
    r'\\(["\\/bfnrt])',
    domain: 'json',
    extraInputs: _jsonInputs,
  ),
  const _OracleCase(
    r'//[^\r\n]*',
    domain: 'json',
    extraInputs: _jsonInputs,
  ),
  const _OracleCase(
    r'/\*(?:[^*]|\*+[^*/])*\*+/',
    domain: 'json',
    extraInputs: _jsonInputs,
  ),
  const _OracleCase(
    r'([A-Za-z_$][A-Za-z0-9_$]*)(?=[ \t]*:)',
    domain: 'json',
    extraInputs: _jsonInputs,
  ),
  const _OracleCase(
    r'[+-]?0[xX][0-9A-Fa-f]+',
    domain: 'json',
    extraInputs: _jsonInputs,
  ),
  const _OracleCase(
    r'[+-]?(?:Infinity|NaN)\b',
    domain: 'json',
    extraInputs: _jsonInputs,
  ),
  const _OracleCase(
    r'/(?:[^/~]|~[01])*',
    domain: 'json',
    extraInputs: _jsonInputs,
  ),
  const _OracleCase(
    r'~([01])',
    domain: 'json',
    extraInputs: _jsonInputs,
  ),
  const _OracleCase(
    r'\$(?:\.[A-Za-z_]\w*|\[\d+\])+',
    domain: 'json',
    extraInputs: _jsonInputs,
  ),
  const _OracleCase(
    r'^\{.*\}$',
    multiLine: true,
    domain: 'json',
    extraInputs: _jsonInputs,
  ),
  const _OracleCase(
    r'"(?<key>[^"\\]+)"[ \t]*:',
    domain: 'json',
    extraInputs: _jsonInputs,
  ),
  const _OracleCase(
    r"'(?:[^'\\\x00-\x1F]|\\(?:['\\/bfnrt]|u[0-9A-Fa-f]{4}))*'",
    domain: 'json',
    extraInputs: _jsonInputs,
  ),
  const _OracleCase(
    r'(?<sign>-)?(?<int>0|[1-9]\d*)(?:\.(?<frac>\d+))?(?:[eE](?<exp>[+-]?\d+))?',
    domain: 'json',
    extraInputs: _jsonInputs,
  ),
  const _OracleCase(
    r'[\x00-\x1F]',
    domain: 'json',
    extraInputs: _jsonInputs,
  ),
  const _OracleCase(
    r',(?=[ \t\r\n]*[\]}])',
    domain: 'json',
    extraInputs: _jsonInputs,
  ),
  const _OracleCase(
    r'\[\s*\]',
    domain: 'json',
    extraInputs: _jsonInputs,
  ),
  const _OracleCase(
    r'\{\s*\}',
    domain: 'json',
    extraInputs: _jsonInputs,
  ),
  const _OracleCase(
    r'true\b',
    domain: 'json',
    extraInputs: _jsonInputs,
  ),
  const _OracleCase(
    r'false\b',
    domain: 'json',
    extraInputs: _jsonInputs,
  ),
  const _OracleCase(
    r'null\b',
    domain: 'json',
    extraInputs: _jsonInputs,
  ),

  // --- Domain 7: Dart Tokenizers (38 patterns) ---
  const _OracleCase(
    r'[A-Za-z_$][A-Za-z0-9_$]*',
    domain: 'dart',
    extraInputs: _dartInputs,
  ),
  const _OracleCase(
    r'(?:class|final|const|sealed|switch|return|async|await|yield)\b',
    domain: 'dart',
    extraInputs: _dartInputs,
  ),
  const _OracleCase(
    r'(?:abstract|base|interface|mixin|extension|typedef|enum|part|import|export)\b',
    domain: 'dart',
    extraInputs: _dartInputs,
  ),
  const _OracleCase(
    r'(?:if|else|for|while|do|try|catch|finally|throw|rethrow|break|continue)\b',
    domain: 'dart',
    extraInputs: _dartInputs,
  ),
  const _OracleCase(
    r"r'[^'\r\n]*'",
    domain: 'dart',
    extraInputs: _dartInputs,
  ),
  const _OracleCase(
    r'r"[^"\r\n]*"',
    domain: 'dart',
    extraInputs: _dartInputs,
  ),
  const _OracleCase(
    r"r'''(?:[^']|'[^']|''[^'])*'''",
    domain: 'dart',
    extraInputs: _dartInputs,
  ),
  const _OracleCase(
    r'r"""(?:[^"]|"[^"]|""[^"])*"""',
    domain: 'dart',
    extraInputs: _dartInputs,
  ),
  const _OracleCase(
    r"'(?:[^'\\\r\n$]|\\.)*'",
    domain: 'dart',
    extraInputs: _dartInputs,
  ),
  const _OracleCase(
    r'"(?:[^"\\\r\n$]|\\.)*"',
    domain: 'dart',
    extraInputs: _dartInputs,
  ),
  const _OracleCase(
    r"'''(?:[^'\\]|\\.|'[^']|''[^'])*'''",
    domain: 'dart',
    extraInputs: _dartInputs,
  ),
  const _OracleCase(
    r'///[^\r\n]*',
    domain: 'dart',
    extraInputs: _dartInputs,
  ),
  const _OracleCase(
    r'/\*\*(?:[^*]|\*+[^*/])*\*+/',
    domain: 'dart',
    extraInputs: _dartInputs,
  ),
  const _OracleCase(
    r'0[xX][0-9A-Fa-f](?:_?[0-9A-Fa-f])*',
    domain: 'dart',
    extraInputs: _dartInputs,
  ),
  const _OracleCase(
    r'\d(?:_?\d)*(?:\.\d(?:_?\d)*)?(?:[eE][+-]?\d(?:_?\d)*)?',
    domain: 'dart',
    extraInputs: _dartInputs,
  ),
  const _OracleCase(
    r'\.\d(?:_?\d)*(?:[eE][+-]?\d(?:_?\d)*)?',
    domain: 'dart',
    extraInputs: _dartInputs,
  ),
  const _OracleCase(
    r'\$([A-Za-z_][A-Za-z0-9_]*)',
    domain: 'dart',
    extraInputs: _dartInputs,
  ),
  const _OracleCase(
    r'\$\{',
    domain: 'dart',
    extraInputs: _dartInputs,
  ),
  const _OracleCase(
    r'\?\.\.',
    domain: 'dart',
    extraInputs: _dartInputs,
  ),
  const _OracleCase(
    r'\.\.\.\?',
    domain: 'dart',
    extraInputs: _dartInputs,
  ),
  const _OracleCase(
    r'\.\.\.',
    domain: 'dart',
    extraInputs: _dartInputs,
  ),
  const _OracleCase(
    r'\?\?=',
    domain: 'dart',
    extraInputs: _dartInputs,
  ),
  const _OracleCase(
    r'>>>=',
    domain: 'dart',
    extraInputs: _dartInputs,
  ),
  const _OracleCase(
    r'~/=',
    domain: 'dart',
    extraInputs: _dartInputs,
  ),
  const _OracleCase(
    r'=>',
    domain: 'dart',
    extraInputs: _dartInputs,
  ),
  const _OracleCase(
    r'\?\.',
    domain: 'dart',
    extraInputs: _dartInputs,
  ),
  const _OracleCase(
    r'\.\.',
    domain: 'dart',
    extraInputs: _dartInputs,
  ),
  const _OracleCase(
    r'>>=|<<=|\+=|-=|\*=|/=|%=|&=|\|=|\^=',
    domain: 'dart',
    extraInputs: _dartInputs,
  ),
  const _OracleCase(
    r'==|!=|<=|>=|&&|\|\||\?\?|~/|\+\+|--',
    domain: 'dart',
    extraInputs: _dartInputs,
  ),
  const _OracleCase(
    r'@([A-Za-z_$][A-Za-z0-9_$]*(?:\.[A-Za-z_$][A-Za-z0-9_$]*)*)',
    domain: 'dart',
    extraInputs: _dartInputs,
  ),
  const _OracleCase(
    r'^#![^\r\n]*',
    domain: 'dart',
    extraInputs: _dartInputs,
  ),
  const _OracleCase(
    r'\p{ID_Start}\p{ID_Continue}*',
    domain: 'dart',
    extraInputs: _dartInputs,
  ),
  const _OracleCase(
    r'([A-Za-z_$][A-Za-z0-9_$]*)(?=\s*\()',
    domain: 'dart',
    extraInputs: _dartInputs,
  ),
  const _OracleCase(
    r'_[A-Za-z0-9_$]*',
    domain: 'dart',
    extraInputs: _dartInputs,
  ),
  const _OracleCase(
    r'\\u\{([0-9A-Fa-f]{1,6})\}',
    domain: 'dart',
    extraInputs: _dartInputs,
  ),
  const _OracleCase(
    r'\\x([0-9A-Fa-f]{2})',
    domain: 'dart',
    extraInputs: _dartInputs,
  ),
  const _OracleCase(
    r'#[A-Za-z_$][A-Za-z0-9_$]*(?:\.[A-Za-z_$][A-Za-z0-9_$]*)*',
    domain: 'dart',
    extraInputs: _dartInputs,
  ),
  const _OracleCase(
    r'[+\-*/%~&|^!<>=?:.,;()\[\]{}]',
    domain: 'dart',
    extraInputs: _dartInputs,
  ),
  const _OracleCase(
    r'\b(?:void|dynamic|Object|Never|Null|bool|int|double|num|String)\b',
    domain: 'dart',
    extraInputs: _dartInputs,
  ),
].toList(growable: false);

// ---------------------------------------------------------------------------
// Group 2: Spotlight Edge-Case Corpus (~36 Distinct Patterns)
// ---------------------------------------------------------------------------

List<_OracleCase> _buildSpotlightCases() => const <_OracleCase>[
  // Sticky surrogate step-back & lone surrogates.
  _OracleCase(r'.', domain: 'spotlight'),
  _OracleCase(r'.', unicode: false, domain: 'spotlight'),
  _OracleCase(r'.+', dotAll: true, domain: 'spotlight'),
  _OracleCase(r'😀', domain: 'spotlight'),
  _OracleCase(r'\uD83D', domain: 'spotlight'),
  _OracleCase(r'\uDE00', domain: 'spotlight'),
  _OracleCase(r'[\uD800-\uDFFF]', domain: 'spotlight'),
  _OracleCase(r'[\uD800-\uDFFF]', unicode: false, domain: 'spotlight'),
  _OracleCase(r'^', multiLine: true, domain: 'spotlight'),
  _OracleCase(r'^.', multiLine: true, domain: 'spotlight'),
  _OracleCase(r'$', multiLine: true, domain: 'spotlight'),
  _OracleCase(r'\B', domain: 'spotlight'),
  _OracleCase(r'(?=😀)', domain: 'spotlight'),
  _OracleCase(r'(?=\uDE00)', domain: 'spotlight'),

  // /iu long-s (ſ) and Kelvin (K) word boundaries & folding.
  _OracleCase(r'\b[a-z]+\b', caseSensitive: false, domain: 'spotlight'),
  _OracleCase(r'\B[a-z]+\B', caseSensitive: false, domain: 'spotlight'),
  _OracleCase(r'\w+', caseSensitive: false, domain: 'spotlight'),
  _OracleCase(r'\W+', caseSensitive: false, domain: 'spotlight'),
  _OracleCase(
    r'\b[a-z]+\b',
    unicode: false,
    caseSensitive: false,
    domain: 'spotlight',
  ),
  _OracleCase(r'[sk]+', caseSensitive: false, domain: 'spotlight'),

  // Nullable-body & nested quantifiers.
  _OracleCase(r'(?:a*)*', domain: 'spotlight'),
  _OracleCase(r'(?:a*)+', domain: 'spotlight'),
  _OracleCase(r'(?:a?)+?', domain: 'spotlight'),
  _OracleCase(r'(?:(?<g>a?)|b)*', domain: 'spotlight'),
  _OracleCase(r'((a)??(a)?){1,3}', domain: 'spotlight'),
  _OracleCase(r'(?:a{0,2}|b*){2,4}?', domain: 'spotlight'),
  _OracleCase(r'(?:^|a)*', multiLine: true, domain: 'spotlight'),
  _OracleCase(r'(?:(?<a>)|(?<b>x))*', domain: 'spotlight'),

  // High-K cross-SDK Unicode properties.
  _OracleCase(r'\p{L}+', domain: 'spotlight'),
  _OracleCase(r'\P{L}+', domain: 'spotlight'),
  _OracleCase(r'\p{Assigned}', domain: 'spotlight'),
  _OracleCase(r'\p{Script=Latin}+', domain: 'spotlight'),
  _OracleCase(r'\p{Script=Han}+', domain: 'spotlight'),
  _OracleCase(r'\p{Lu}+', caseSensitive: false, domain: 'spotlight'),
  _OracleCase(
    r'\p{Script=Deseret}+',
    caseSensitive: false,
    domain: 'spotlight',
  ),

  // Trailing positive lookahead with captures & assertions.
  _OracleCase(r'foo(?=bar)', domain: 'spotlight'),
  _OracleCase(r'a(?=(b+))', domain: 'spotlight'),
  _OracleCase(r'(?<h>[a-z]+)(?=(?<t>\d+))|(?<w>\d+)', domain: 'spotlight'),
  _OracleCase(r'(?=\b\w+)', domain: 'spotlight'),
  _OracleCase(r'a*(?=b$)', multiLine: true, domain: 'spotlight'),
];

// ---------------------------------------------------------------------------
// Group 3: Deterministic Seeded Pattern Generator (~960 Distinct Patterns)
// ---------------------------------------------------------------------------

/// Fast cross-SDK safe Unicode properties (1-3ms compile, 0 diffs on 3.12/3.14).
const List<String> _fastUnicodeProps = <String>[
  'ASCII',
  'ASCII_Hex_Digit',
  'Hex_Digit',
  'White_Space',
  'Emoji',
  'Emoji_Presentation',
  'Math',
  'Nd',
  'Sc',
  'Pd',
  'Ps',
  'Pe',
  'Zs',
  'Cs',
  'Any',
  'Script=Greek',
  'Script=Cyrillic',
  'Script=Hiragana',
  'Script=Katakana',
  'Script=Hebrew',
  'Script=Arabic',
  'Script=Deseret',
  'scx=Greek',
  'scx=Devanagari',
  'Upper',
  'Lower',
  'Lu',
  'Ll',
];

/// High-K cross-SDK safe Unicode properties (kept at <= 2% generator weight).
const List<String> _highKUnicodeProps = <String>[
  'L',
  'Letter',
  'Alphabetic',
  'ID_Start',
  'ID_Continue',
  'Assigned',
  'Script=Latin',
  'Script=Han',
  'P',
  'N',
  'S',
  'Z',
  'C',
];

const List<String> _asciiLiterals = <String>[
  'a',
  'b',
  'c',
  'd',
  'e',
  'f',
  'k',
  's',
  'x',
  'A',
  'B',
  'K',
  'S',
  '0',
  '1',
  '9',
  '_',
  ' ',
  r'\t',
  r'\n',
  r'\r',
  r'\x00',
  r'\.',
  '-',
  r'\/',
  r'\$',
  r'\^',
];

const List<String> _unicodeLiterals = <String>[
  'ſ',
  'K',
  'ß',
  'α',
  'Ω',
  'Д',
  '中',
  'あ',
  '😀',
  '🚀',
  '𐐀',
  '𐐨',
  r'\u{1F600}',
  r'\u{10400}',
  r'\uD800',
  r'\uDC00',
  r'\u2028',
  r'\u2029',
];

const List<String> _legacyNonAsciiLiterals = <String>[
  'ſ',
  'K',
  'ß',
  'α',
  'Ω',
  'Д',
  '中',
  'あ',
  r'\uD800',
  r'\uDC00',
  r'\uD83D',
  r'\uDE00',
  r'\u2028',
  r'\u2029',
];

const List<String> _shorthands = <String>[
  r'\d',
  r'\D',
  r'\w',
  r'\W',
  r'\s',
  r'\S',
];

const List<String> _assertions = <String>[r'^', r'$', r'\b', r'\B'];

const List<String> _captureNames = <String>[
  'g0',
  'k1',
  'val',
  'a_b',
  r'$_0',
  'α',
  'π',
  'β',
];

final class _OraclePatternGen {
  _OraclePatternGen(this._rng);

  final Random _rng;
  var _capCount = 0;

  String generate({required bool unicode}) {
    _capCount = 0;
    final template = _rng.nextInt(10);
    switch (template) {
      case 0:
      case 1:
        // Compound alternation / sequence.
        return _genAlternation(
          unicode: unicode,
          depth: 0,
          allowLookahead: true,
        );
      case 2:
        // Nullable-body quantifier spotlight (omit trailing suffix on unbounded
        // outer quantifier to avoid catastrophic backtracking in dart:core RegExp).
        final body = _genNullableBody(unicode: unicode);
        if (_rng.nextBool()) {
          final q = _pickQuantifier(allowZero: true);
          return '$body$q';
        }
        final q = _pickBoundedQuantifier(allowZero: true);
        final tail = _genQuantifiedAtom(unicode: unicode, depth: 1);
        return '$body$q$tail';
      case 3:
        // Capture-rich sequence with optional & repeated captures.
        final a = _genCapture(unicode: unicode, depth: 1);
        final b = _genQuantifiedAtom(unicode: unicode, depth: 1);
        final c = _rng.nextBool()
            ? _genCapture(unicode: unicode, depth: 1)
            : _genAtom(unicode: unicode, depth: 1);
        return '$a$b$c';
      case 4:
        // Assertion-anchored pattern.
        final pre = _assertions[_rng.nextInt(_assertions.length)];
        final mid = _genSequence(
          unicode: unicode,
          depth: 1,
          minLen: 1,
          maxLen: 3,
        );
        final post = _rng.nextBool()
            ? _assertions[_rng.nextInt(_assertions.length)]
            : '';
        return '$pre$mid$post';
      case 5:
        // Trailing positive lookahead (single or multi-branch).
        final head = _genSequence(
          unicode: unicode,
          depth: 1,
          minLen: 0,
          maxLen: 2,
        );
        final la = _genSequence(
          unicode: unicode,
          depth: 2,
          minLen: 1,
          maxLen: 2,
        );
        if (_rng.nextBool()) {
          final head2 = _genSequence(
            unicode: unicode,
            depth: 1,
            minLen: 1,
            maxLen: 2,
          );
          final la2 = _genSequence(
            unicode: unicode,
            depth: 2,
            minLen: 1,
            maxLen: 2,
          );
          return '$head(?=$la)|$head2(?=$la2)';
        }
        return '$head(?=$la)';
      case 6:
        // Unicode property / character-class heavy.
        final c1 = unicode
            ? _genUnicodePropAtom(allowHighK: true)
            : _genCharClass(unicode: false);
        final q1 = _pickQuantifier(allowZero: true);
        final c2 = _genCharClass(unicode: unicode);
        final q2 = _pickQuantifier(allowZero: false);
        return '$c1$q1$c2$q2';
      case 7:
        // Surrogate / astral / case-fold literal heavy.
        final pool = unicode ? _unicodeLiterals : _legacyNonAsciiLiterals;
        final parts = <String>[];
        final n = 1 + _rng.nextInt(3);
        for (var i = 0; i < n; i++) {
          final lit = pool[_rng.nextInt(pool.length)];
          parts.add(
            _rng.nextBool() ? '$lit${_pickQuantifier(allowZero: true)}' : lit,
          );
        }
        return parts.join();
      case 8:
        // Nested group with alternation and optional capture.
        final inner = _genAlternation(
          unicode: unicode,
          depth: 2,
          allowLookahead: false,
        );
        final wrapped = _wrapGroup(inner);
        if (_rng.nextBool()) {
          final q = _pickBoundedQuantifier(allowZero: true);
          final suffix = _genAtom(unicode: unicode, depth: 2);
          return '$wrapped$q$suffix';
        }
        final q = _pickQuantifier(allowZero: true);
        return '$wrapped$q';
      default:
        // Mixed realistic token fragment.
        return _genSequence(unicode: unicode, depth: 0, minLen: 2, maxLen: 4);
    }
  }

  String _genAlternation({
    required bool unicode,
    required int depth,
    required bool allowLookahead,
  }) {
    final branches = 1 + _rng.nextInt(3);
    final out = <String>[];
    for (var i = 0; i < branches; i++) {
      var seq = _genSequence(
        unicode: unicode,
        depth: depth + 1,
        minLen: 1,
        maxLen: 3,
      );
      if (allowLookahead && depth == 0 && _rng.nextInt(6) == 0) {
        final la = _genSequence(
          unicode: unicode,
          depth: depth + 2,
          minLen: 1,
          maxLen: 2,
        );
        seq = '$seq(?=$la)';
      }
      out.add(seq);
    }
    return out.join('|');
  }

  String _genSequence({
    required bool unicode,
    required int depth,
    required int minLen,
    required int maxLen,
  }) {
    final len = minLen + _rng.nextInt(maxLen - minLen + 1);
    final buf = StringBuffer();
    for (var i = 0; i < len; i++) {
      if (_rng.nextInt(7) == 0) {
        buf.write(_assertions[_rng.nextInt(_assertions.length)]);
      } else {
        buf.write(_genQuantifiedAtom(unicode: unicode, depth: depth));
      }
    }
    return buf.toString();
  }

  String _genQuantifiedAtom({required bool unicode, required int depth}) {
    final atom = _genAtom(unicode: unicode, depth: depth);
    if (_rng.nextInt(3) == 0) {
      // Avoid unbounded quantifiers around arbitrary compound groups with
      // following siblings so backtracking dart:core RegExp never hits ReDoS.
      final q = atom.startsWith('(')
          ? _pickBoundedQuantifier(allowZero: true)
          : _pickQuantifier(allowZero: true);
      return '$atom$q';
    }
    return atom;
  }

  String _genAtom({required bool unicode, required int depth}) {
    final roll = _rng.nextInt(100);
    if (roll < 30) {
      return _asciiLiterals[_rng.nextInt(_asciiLiterals.length)];
    }
    if (roll < 46) {
      final pool = unicode ? _unicodeLiterals : _legacyNonAsciiLiterals;
      return pool[_rng.nextInt(pool.length)];
    }
    if (roll < 56) {
      return '.';
    }
    if (roll < 66) {
      return _shorthands[_rng.nextInt(_shorthands.length)];
    }
    if (roll < 78) {
      return _genCharClass(unicode: unicode);
    }
    if (unicode && roll < 88) {
      return _genUnicodePropAtom(allowHighK: _rng.nextInt(15) == 0);
    }
    if (depth < 2 && _capCount < 4 && roll < 95) {
      return _genCapture(unicode: unicode, depth: depth + 1);
    }
    if (depth < 2) {
      final inner = _genAlternation(
        unicode: unicode,
        depth: depth + 1,
        allowLookahead: false,
      );
      return '(?:$inner)';
    }
    return _asciiLiterals[_rng.nextInt(_asciiLiterals.length)];
  }

  String _genCapture({required bool unicode, required int depth}) {
    final inner = _genAlternation(
      unicode: unicode,
      depth: depth + 1,
      allowLookahead: false,
    );
    return _wrapGroup(inner);
  }

  String _wrapGroup(String inner) {
    if (_capCount < 4 && _rng.nextInt(4) != 0) {
      final idx = _capCount++;
      if (_rng.nextBool()) {
        final name = '${_captureNames[idx % _captureNames.length]}$idx';
        return '(?<$name>$inner)';
      }
      return '($inner)';
    }
    return '(?:$inner)';
  }

  String _genNullableBody({required bool unicode}) {
    final a = _genAtom(unicode: unicode, depth: 2);
    final b = _genAtom(unicode: unicode, depth: 2);
    switch (_rng.nextInt(4)) {
      case 0:
        return _wrapGroup('$a?');
      case 1:
        return _wrapGroup('$a*|$b?');
      case 2:
        return _wrapGroup('|${_wrapGroup(a)}');
      default:
        return _wrapGroup('${_wrapGroup('$a??')}$b?');
    }
  }

  String _genUnicodePropAtom({required bool allowHighK}) {
    final neg = _rng.nextBool() ? 'P' : 'p';
    final useHighK = allowHighK && _rng.nextInt(10) == 0;
    final pool = useHighK ? _highKUnicodeProps : _fastUnicodeProps;
    final prop = pool[_rng.nextInt(pool.length)];
    return '\\$neg{$prop}';
  }

  String _genCharClass({required bool unicode}) {
    final neg = _rng.nextInt(3) == 0 ? '^' : '';
    final itemCount = _rng.nextInt(4); // 0 -> [] or [^]
    if (itemCount == 0) {
      return '[$neg]';
    }
    const classItems = <String>[
      'a',
      'b',
      'a-d',
      '0-9',
      'A-F',
      '_',
      r'\-',
      r'\]',
      r'\\',
      r'\^',
      r'\n',
      r'\r',
      r'\t',
      r'\d',
      r'\w',
      r'\s',
      'ſ',
      'K',
      r'\uD800-\uDBFF',
      r'\uDC00-\uDFFF',
    ];
    final buf = StringBuffer('[$neg');
    for (var i = 0; i < itemCount; i++) {
      if (unicode && _rng.nextInt(8) == 0) {
        buf.write(_genUnicodePropAtom(allowHighK: false));
      } else {
        buf.write(classItems[_rng.nextInt(classItems.length)]);
      }
    }
    buf.write(']');
    return buf.toString();
  }

  String _pickBoundedQuantifier({required bool allowZero}) {
    final lazy = _rng.nextInt(3) == 0 ? '?' : '';
    switch (_rng.nextInt(4)) {
      case 0:
        return allowZero ? '?$lazy' : '{1,2}$lazy';
      case 1:
        final m = allowZero ? _rng.nextInt(3) : 1 + _rng.nextInt(2);
        return '{$m}$lazy';
      case 2:
        final m = allowZero ? _rng.nextInt(2) : 1;
        return '{$m,${m + 1}}$lazy';
      default:
        final m = allowZero ? _rng.nextInt(2) : 1;
        return '{$m,${m + 2}}$lazy';
    }
  }

  String _pickQuantifier({required bool allowZero}) {
    final lazy = _rng.nextInt(3) == 0 ? '?' : '';
    final choice = _rng.nextInt(6);
    switch (choice) {
      case 0:
        return allowZero ? '*$lazy' : '+$lazy';
      case 1:
        return '+$lazy';
      case 2:
        return allowZero ? '?$lazy' : '{1,2}$lazy';
      case 3:
        final m = allowZero ? _rng.nextInt(3) : 1 + _rng.nextInt(2);
        return '{$m}$lazy';
      case 4:
        final m = allowZero ? _rng.nextInt(3) : 1 + _rng.nextInt(2);
        return '{$m,}$lazy';
      default:
        final m = allowZero ? _rng.nextInt(3) : 1 + _rng.nextInt(2);
        final n = m + 1 + _rng.nextInt(3);
        return '{$m,$n}$lazy';
    }
  }
}

List<_OracleCase> _buildGeneratedOracleCases() {
  final rng = Random(0x5EED_04A1);
  final gen = _OraclePatternGen(rng);

  final seenPatterns = <String>{
    for (final c in _buildRealWorldCorpus()) c.pattern,
    for (final c in _buildSpotlightCases()) c.pattern,
  };

  final cases = <_OracleCase>[];
  const perTuple = 60; // 16 * 60 = 960 net-new unique pattern strings!
  for (final unicode in const <bool>[true, false]) {
    for (final caseSensitive in const <bool>[true, false]) {
      for (final multiLine in const <bool>[false, true]) {
        for (final dotAll in const <bool>[false, true]) {
          var added = 0;
          var attempts = 0;
          while (added < perTuple) {
            attempts++;
            if (attempts > 5000) {
              throw StateError(
                'Unable to generate $perTuple distinct patterns for '
                '(u=$unicode, cs=$caseSensitive, m=$multiLine, s=$dotAll)',
              );
            }
            final pattern = gen.generate(unicode: unicode);
            if (!seenPatterns.add(pattern)) continue;
            cases.add(
              _OracleCase(
                pattern,
                unicode: unicode,
                caseSensitive: caseSensitive,
                multiLine: multiLine,
                dotAll: dotAll,
              ),
            );
            added++;
          }
        }
      }
    }
  }
  return cases;
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

void main() {
  final realWorldCorpus = _buildRealWorldCorpus();
  final spotlightCases = _buildSpotlightCases();
  final generatedCases = _buildGeneratedOracleCases();

  test('oracle suite covers >= 1,000 distinct patterns, >= 1,000 pattern+flag '
      'keys, all 7 real-world domains, and all 16 flag tuples', () {
    final allCases = <_OracleCase>[
      ...realWorldCorpus,
      ...spotlightCases,
      ...generatedCases,
    ];
    final distinctPatterns = <String>{for (final c in allCases) c.pattern};
    final distinctKeys = <String>{for (final c in allCases) c.key};

    expect(distinctPatterns.length, greaterThanOrEqualTo(1000));
    expect(distinctKeys.length, greaterThanOrEqualTo(1000));
    expect(
      allCases.map((c) => c.domain).toSet(),
      containsAll(const <String>[
        'markdown',
        'yaml',
        'html',
        'uri',
        'semver',
        'json',
        'dart',
      ]),
    );
    expect(allCases.map((c) => c.flagMask).toSet().length, 16);
  });

  group('Group 1 — Real-world 7-domain corpus vs dart:core RegExp', () {
    for (final domain in const <String>[
      'markdown',
      'yaml',
      'html',
      'uri',
      'semver',
      'json',
      'dart',
    ]) {
      test('domain: $domain', () {
        final domainCases = realWorldCorpus
            .where((c) => c.domain == domain)
            .toList();
        expect(domainCases.length, greaterThanOrEqualTo(25));
        for (final c in domainCases) {
          _verifyPatternAgainstDartRegExp(
            c,
            inputs: <String>[...c.extraInputs, ..._sharedInputs.take(6)],
          );
        }
      });
    }
  });

  group('Group 2 — Spotlight edge cases & exact capture-span disambiguation', () {
    test('exact (start, end) capture-span tuples on ambiguous repeated-char, '
        'nullable, reset, and lookahead patterns', () {
      void expectExactCaptures(
        String pattern,
        String input, {
        int start = 0,
        required int expectedStart,
        required int expectedEnd,
        required List<(int, int)?> expectedCaptures,
      }) {
        final compiled = compileScanner(
          <RuleSpec>[RuleSpec('r0', RulePattern.regexp(pattern))],
          matchPolicy: MatchPolicy.leftmostFirst,
          allowEmptyMatch: true,
          checkShadowing: false,
        );
        final ir = compiled.toIr();
        final m = interpretScannerIr(ir, input, start);
        expect(m, isNotNull, reason: 'Expected match for /$pattern/ on $input');
        expect(m!.start, expectedStart);
        expect(m.end, expectedEnd);
        expect(m.captures, expectedCaptures);

        // Also cross-check against dart:core RegExp substrings.
        final re = RegExp(pattern, unicode: true).matchAsPrefix(input, start);
        expect(re, isNotNull);
        expect(re!.start, expectedStart);
        expect(re.end, expectedEnd);
        for (var g = 1; g <= re.groupCount; g++) {
          final span = m.captures[g - 1];
          expect(
            span == null ? null : input.substring(span.$1, span.$2),
            re.group(g),
          );
        }
      }

      expectExactCaptures(
        r'(a*)(a*)',
        'aa',
        expectedStart: 0,
        expectedEnd: 2,
        expectedCaptures: const <(int, int)?>[(0, 2), (2, 2)],
      );
      expectExactCaptures(
        r'(a*?)(a*)',
        'aa',
        expectedStart: 0,
        expectedEnd: 2,
        expectedCaptures: const <(int, int)?>[(0, 0), (0, 2)],
      );
      expectExactCaptures(
        r'(a+?)(a+)',
        'aaa',
        expectedStart: 0,
        expectedEnd: 3,
        expectedCaptures: const <(int, int)?>[(0, 1), (1, 3)],
      );
      expectExactCaptures(
        r'((a)??(a)?)?',
        'a',
        expectedStart: 0,
        expectedEnd: 1,
        expectedCaptures: const <(int, int)?>[(0, 1), null, (0, 1)],
      );
      // ECMA-262 RepeatMatcher zero-length guard: optional 2nd iter does not match empty.
      expectExactCaptures(
        r'(a?){1,2}',
        'a',
        expectedStart: 0,
        expectedEnd: 1,
        expectedCaptures: const <(int, int)?>[(0, 1)],
      );
      // Mandatory 2nd iter DOES match empty at offset 1.
      expectExactCaptures(
        r'(a?){2}',
        'a',
        expectedStart: 0,
        expectedEnd: 1,
        expectedCaptures: const <(int, int)?>[(1, 1)],
      );
      // Capture reset on non-participating second iteration.
      expectExactCaptures(
        r'(?:(a)|b)*',
        'ab',
        expectedStart: 0,
        expectedEnd: 2,
        expectedCaptures: const <(int, int)?>[null],
      );
      expectExactCaptures(
        r'(?:(a)|b)*',
        'ba',
        expectedStart: 0,
        expectedEnd: 2,
        expectedCaptures: const <(int, int)?>[(1, 2)],
      );
      // Trailing lookahead capture legitimately extends beyond match.end.
      expectExactCaptures(
        r'a(?=(b+))',
        'abbb',
        expectedStart: 0,
        expectedEnd: 1,
        expectedCaptures: const <(int, int)?>[(1, 4)],
      );
      // Named captures disambiguating identical character runs.
      expectExactCaptures(
        r'(?<k>a+)(?<v>a+)',
        'aaa',
        expectedStart: 0,
        expectedEnd: 3,
        expectedCaptures: const <(int, int)?>[(0, 2), (2, 3)],
      );
      // Nested nullable quantifiers.
      expectExactCaptures(
        r'(a*)*',
        'aa',
        expectedStart: 0,
        expectedEnd: 2,
        expectedCaptures: const <(int, int)?>[(0, 2)],
      );
      expectExactCaptures(
        r'(a*)*?',
        'aa',
        expectedStart: 0,
        expectedEnd: 0,
        expectedCaptures: const <(int, int)?>[null],
      );
    });

    test('sticky surrogate step-back, /iu word boundaries, nullable loops, '
        'high-K Unicode properties, and trailing lookahead', () {
      const extraSpotlightInputs = <String>[
        '\uD83D\uDE00',
        'a\uD83D\uDE00b',
        '\uD800\uDC00\uD800',
        '\uDC00\uD800',
        '\n\uD83D\uDE00',
        '\uD83D\uD83D\uDE00',
        'foobar foo baz abbb 123abc',
        'ſK sK -ſ- -K- aſb aKb',
        '𐐀𐐨𐐷 Latin漢語123',
      ];
      final inputs = <String>[..._sharedInputs, ...extraSpotlightInputs];
      for (final c in spotlightCases) {
        _verifyPatternAgainstDartRegExp(c, inputs: inputs);
      }
    });
  });

  group('Group 3 — Seeded generated patterns across all 16 flag tuples', () {
    for (final unicode in const <bool>[true, false]) {
      for (final caseSensitive in const <bool>[true, false]) {
        test('quadrant unicode=$unicode, caseSensitive=$caseSensitive', () {
          final quadrant = generatedCases
              .where(
                (c) => c.unicode == unicode && c.caseSensitive == caseSensitive,
              )
              .toList();
          expect(quadrant.length, 240);
          for (final c in quadrant) {
            _verifyPatternAgainstDartRegExp(c, inputs: _sharedInputs);
          }
        });
      }
    }
  });
}
