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

/// Tier 4 opaque-box E2E test suite: 12 real-world application scenarios
/// across `code`, `table`, and `regexp` runtime modes (plus CLI 6-mode &
/// `build_runner` / `build.yaml` workflow).
@Timeout(Duration(minutes: 4))
library;

import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import 'e2e_helpers.dart';

const _jsonMarker = '__RE2DART_T4_JSON__';

void main() {
  // =========================================================================
  // Batch A — Real-World Scenarios 1–6 (13 tests, 1 batched build_runner run)
  // =========================================================================
  group('Tier 4 Batch A — Scenarios 1–6 (JSON, Markdown, URI, SemVer, Calc, Dart)', () {
    late E2eTempPackageResult batchA;
    late Map<String, Object?> reportA;

    setUpAll(() async {
      batchA = await E2eWorkspacePaths.runTempBuildAndExecute(
        libFiles: _buildBatchALibFiles(),
        entryMainDart: _batchAEntryMainDart,
      );
      expect(
        batchA.pubGetResult.succeeded,
        isTrue,
        reason: 'Batch A pub get failed:\n${batchA.pubGetResult}',
      );
      expect(
        batchA.buildResult.succeeded,
        isTrue,
        reason: 'Batch A build_runner failed:\n${batchA.buildResult}',
      );
      expect(
        batchA.runResult,
        isNotNull,
        reason: 'Batch A execution was skipped.',
      );
      expect(
        batchA.runResult!.succeeded,
        isTrue,
        reason:
            'Batch A bin/main.dart failed:\n${batchA.runResult}\n'
            'STDOUT:\n${batchA.runResult!.stdout}\n'
            'STDERR:\n${batchA.runResult!.stderr}',
      );
      reportA = _decodeMarkedReport(batchA.runResult!);
    });

    // -----------------------------------------------------------------------
    // Scenario 1: JSON Lexer
    // -----------------------------------------------------------------------
    group('Scenario 1: JSON Lexer', () {
      test(
        'T4-01a: realistic multi-line JSON tokenization + 3-mode parity + 15-bit table check',
        () {
          _expectThreeModeArtifacts(batchA.generatedFiles, 'lib/s01_json');

          final s1 = _asMap(reportA['s01']);
          final doc = _expectThreeModeEqual(_asMap(s1['doc']), 's01.doc');
          expect(doc['error'], isNull);

          final tokens = _asMapList(doc['tokens']);
          expect(tokens, hasLength(47));

          _expectTok(
            tokens[0],
            kind: 'lbrace',
            start: 0,
            end: 1,
            line: 0,
            col: 0,
            text: '{',
          );
          _expectTok(
            tokens[3],
            kind: 'string',
            start: 12,
            end: 42,
            line: 1,
            col: 10,
            data: <String, Object?>{'raw': r're2dart \"fast\"\n\t\\\u0041'},
          );
          _expectTok(
            tokens[7],
            kind: 'int',
            start: 57,
            end: 58,
            line: 2,
            col: 13,
            data: <String, Object?>{'value': 1},
          );
          _expectTok(
            tokens[11],
            kind: 'int',
            start: 69,
            end: 72,
            line: 3,
            col: 9,
            data: <String, Object?>{'value': -42},
          );

          // Verify float, sci, booleans, empty string, null, and trailing array/brace.
          _expectTok(
            tokens[15],
            kind: 'float',
            data: <String, Object?>{'value': 3.14159},
          );
          _expectTok(
            tokens[19],
            kind: 'float',
            data: <String, Object?>{'value': -2500.0},
          );
          _expectTok(tokens[23], kind: 'true', text: 'true');
          _expectTok(tokens[27], kind: 'false', text: 'false');
          _expectTok(
            tokens[31],
            kind: 'string',
            data: <String, Object?>{'raw': ''},
          );
          _expectTok(tokens[35], kind: 'null', text: 'null');

          _expectTok(tokens[39], kind: 'lbracket', text: '[');
          _expectTok(
            tokens[40],
            kind: 'int',
            data: <String, Object?>{'value': 0},
          );
          _expectTok(tokens[41], kind: 'comma', text: ',');
          _expectTok(
            tokens[42],
            kind: 'int',
            data: <String, Object?>{'value': 100},
          );
          _expectTok(tokens[43], kind: 'comma', text: ',');
          _expectTok(
            tokens[44],
            kind: 'float',
            data: <String, Object?>{'value': 1000000.0},
          );
          _expectTok(tokens[45], kind: 'rbracket', text: ']');
          _expectTok(
            tokens[46],
            kind: 'rbrace',
            start: 203,
            end: 204,
            line: 11,
            col: 0,
            text: '}',
          );
        },
      );

      test(
        'T4-01b: invalid JSON token, 64-bit integer overflow & unclosed string error spans across all 3 modes',
        () {
          final s1 = _asMap(reportA['s01']);

          final errRes = _expectThreeModeEqual(_asMap(s1['err']), 's01.err');
          final errInfo = _asMap(errRes['error']);
          expect(errInfo['message'], contains('Unexpected character'));
          expect(errInfo['start'], equals(15));
          expect(errInfo['end'], equals(16));
          expect(errInfo['line'], equals(2));
          expect(errInfo['col'], equals(2));
          expect(errInfo['text'], equals('@'));

          final ovRes = _expectThreeModeEqual(_asMap(s1['ov']), 's01.ov');
          final ovTokens = _asMapList(ovRes['tokens']);
          expect(
            ovTokens.map((t) => t['kind']),
            equals(<String>['lbrace', 'string', 'colon']),
          );
          final ovErr = _asMap(ovRes['error']);
          expect(ovErr['start'], equals(8));
          expect(ovErr['end'], equals(37));
          expect(ovErr['line'], equals(0));
          expect(ovErr['col'], equals(8));
          expect(ovErr['text'], equals('99999999999999999999999999999'));

          final uncRes = _expectThreeModeEqual(_asMap(s1['unc']), 's01.unc');
          final uncTokens = _asMapList(uncRes['tokens']);
          expect(
            uncTokens.map((t) => t['kind']),
            equals(<String>['lbrace', 'string', 'colon']),
          );
          final uncErr = _asMap(uncRes['error']);
          expect(uncErr['message'], contains('Unexpected character'));
          expect(uncErr['start'], equals(6));
          expect(uncErr['end'], equals(7));
          expect(uncErr['line'], equals(0));
          expect(uncErr['col'], equals(6));
          expect(uncErr['text'], equals('"'));
        },
      );
    });

    // -----------------------------------------------------------------------
    // Scenario 2: Markdown 19-Construct Lexical Scanner
    // -----------------------------------------------------------------------
    group('Scenario 2: Markdown 19-Construct Lexical Scanner', () {
      test(
        'T4-02a: full 19-construct multi-line Markdown tokenization + 3-mode parity + 15-bit table check',
        () {
          _expectThreeModeArtifacts(batchA.generatedFiles, 'lib/s02_markdown');

          final s2 = _asMap(reportA['s02']);
          final doc = _expectThreeModeEqual(_asMap(s2['doc']), 's02.doc');
          expect(doc['error'], isNull);

          final tokens = _asMapList(doc['tokens']);
          expect(tokens, hasLength(72));

          final counts = <String, int>{};
          for (final t in tokens) {
            final kind = t['kind'] as String;
            counts[kind] = (counts[kind] ?? 0) + 1;
          }
          expect(
            counts,
            equals(<String, int>{
              'atxHeading': 2,
              'fencedCodeOpen': 1,
              'fencedCodeClose': 1,
              'thematicBreak': 1,
              'blockquote': 1,
              'unorderedList': 1,
              'orderedList': 1,
              'image': 1,
              'link': 1,
              'autolink': 1,
              'inlineCode': 1,
              'strong': 4,
              'emphasis': 4,
              'strikethrough': 2,
              'escapedChar': 2,
              'hardBreak': 1,
              'newline': 9,
              'whitespace': 18,
              'text': 20,
            }),
          );

          final headings = tokens
              .where((t) => t['kind'] == 'atxHeading')
              .toList();
          expect(_asMap(headings[0]['data'])['hashes'], equals('#'));
          expect(_asMap(headings[1]['data'])['hashes'], equals('###'));

          final ord = tokens.firstWhere((t) => t['kind'] == 'orderedList');
          expect(_asMap(ord['data'])['num'], equals(1));

          final link = tokens.firstWhere((t) => t['kind'] == 'link');
          expect(
            _asMap(link['data']),
            equals(<String, Object?>{
              'label': 'Dart',
              'url': 'https://dart.dev',
            }),
          );

          final img = tokens.firstWhere((t) => t['kind'] == 'image');
          expect(
            _asMap(img['data']),
            equals(<String, Object?>{'alt': 'logo', 'url': 'img.png'}),
          );

          final auto = tokens.firstWhere((t) => t['kind'] == 'autolink');
          expect(_asMap(auto['data'])['href'], equals('https://pub.dev'));

          final code = tokens.firstWhere((t) => t['kind'] == 'inlineCode');
          expect(_asMap(code['data'])['code'], equals('code'));

          final fOpen = tokens.firstWhere((t) => t['kind'] == 'fencedCodeOpen');
          expect(
            _asMap(fOpen['data']),
            equals(<String, Object?>{'fence': '```', 'info': 'dart'}),
          );

          final fClose = tokens.firstWhere(
            (t) => t['kind'] == 'fencedCodeClose',
          );
          expect(_asMap(fClose['data'])['fence'], equals('```'));

          // Trailing lookahead on hardBreak (`  +(?=\r?\n)`) must leave `\n` unconsumed.
          final hbIdx = tokens.indexWhere((t) => t['kind'] == 'hardBreak');
          expect(hbIdx, greaterThan(0));
          expect(tokens[hbIdx + 1]['kind'], equals('newline'));
          expect(tokens[hbIdx]['end'], equals(tokens[hbIdx + 1]['start']));
        },
      );

      test(
        'T4-02b: Markdown CRLF/BOF/EOF multiLine anchors, trailing lookahead restoration & unmatched backtick across all 3 modes',
        () {
          final s2 = _asMap(reportA['s02']);

          final edge = _expectThreeModeEqual(_asMap(s2['edge']), 's02.edge');
          expect(edge['error'], isNull);
          final tokens = _asMapList(edge['tokens']);
          expect(tokens, hasLength(12));
          _expectTok(
            tokens[0],
            kind: 'atxHeading',
            start: 0,
            end: 7,
            data: <String, Object?>{'hashes': '######'},
          );
          _expectTok(tokens[1], kind: 'text', start: 7, end: 9, text: 'H6');
          _expectTok(
            tokens[2],
            kind: 'newline',
            start: 9,
            end: 11,
            text: '\r\n',
          );
          _expectTok(
            tokens[3],
            kind: 'thematicBreak',
            start: 11,
            end: 14,
            text: '***',
          );
          _expectTok(
            tokens[4],
            kind: 'newline',
            start: 14,
            end: 16,
            text: '\r\n',
          );
          _expectTok(
            tokens[5],
            kind: 'fencedCodeOpen',
            start: 16,
            end: 21,
            data: <String, Object?>{'fence': '~~~', 'info': 'sh'},
          );
          _expectTok(
            tokens[6],
            kind: 'newline',
            start: 21,
            end: 23,
            text: '\r\n',
          );
          _expectTok(tokens[7], kind: 'text', start: 23, end: 27, text: 'echo');
          _expectTok(
            tokens[8],
            kind: 'whitespace',
            start: 27,
            end: 28,
            text: ' ',
          );
          _expectTok(tokens[9], kind: 'text', start: 28, end: 30, text: 'hi');
          _expectTok(
            tokens[10],
            kind: 'newline',
            start: 30,
            end: 32,
            text: '\r\n',
          );
          _expectTok(
            tokens[11],
            kind: 'fencedCodeClose',
            start: 32,
            end: 35,
            data: <String, Object?>{'fence': '~~~'},
          );

          final errRes = _expectThreeModeEqual(_asMap(s2['err']), 's02.err');
          final err = _asMap(errRes['error']);
          expect(err['message'], contains('Unexpected character'));
          expect(err['start'], equals(9));
          expect(err['end'], equals(10));
          expect(err['line'], equals(1));
          expect(err['col'], equals(4));
          expect(err['text'], equals('`'));
        },
      );
    });

    // -----------------------------------------------------------------------
    // Scenario 3: RFC 3986 URI / URL Tokenizer
    // -----------------------------------------------------------------------
    group('Scenario 3: RFC 3986 URI / URL Tokenizer', () {
      test(
        'T4-03a: multi-line RFC 3986 URIs with present vs absent nullable captures + percent-encoding + 3-mode parity',
        () {
          _expectThreeModeArtifacts(batchA.generatedFiles, 'lib/s03_uri');

          final s3 = _asMap(reportA['s03']);
          final doc = _expectThreeModeEqual(_asMap(s3['doc']), 's03.doc');
          expect(doc['error'], isNull);

          final tokens = _asMapList(doc['tokens']);
          expect(tokens, hasLength(5));

          _expectTok(
            tokens[0],
            kind: 'uriAuth',
            start: 12,
            end: 85,
            line: 1,
            col: 0,
            data: <String, Object?>{
              'scheme': 'https',
              'userinfo': 'alice%20b',
              'host': 'api.example.com',
              'port': 8443,
              'path': '/v1/items%2F42',
              'query': 'sort=asc&q=a%20b',
              'fragment': 'top',
            },
          );
          _expectTok(
            tokens[1],
            kind: 'uriAuth',
            start: 86,
            end: 113,
            line: 2,
            col: 0,
            data: <String, Object?>{
              'scheme': 'http',
              'userinfo': null,
              'host': 'localhost',
              'port': null,
              'path': '/index.html',
              'query': null,
              'fragment': null,
            },
          );
          _expectTok(
            tokens[2],
            kind: 'uriAuth',
            start: 114,
            end: 140,
            line: 3,
            col: 0,
            data: <String, Object?>{
              'scheme': 'ftp',
              'userinfo': null,
              'host': 'files.example.org',
              'port': 21,
              'path': '',
              'query': null,
              'fragment': null,
            },
          );
          _expectTok(
            tokens[3],
            kind: 'uriOpaque',
            start: 141,
            end: 180,
            line: 4,
            col: 0,
            data: <String, Object?>{
              'scheme': 'mailto',
              'opaque': 'dev%2Bops@example.org',
              'query': 'subject=hi',
              'fragment': null,
            },
          );
          _expectTok(
            tokens[4],
            kind: 'uriOpaque',
            start: 181,
            end: 208,
            line: 5,
            col: 0,
            data: <String, Object?>{
              'scheme': 'urn',
              'opaque': 'ietf:rfc:3986',
              'query': null,
              'fragment': 'section-3',
            },
          );
        },
      );

      test(
        'T4-03b: invalid URI onUnmatched & 64-bit int? port overflow SourceSpanFormatException across all 3 modes',
        () {
          final s3 = _asMap(reportA['s03']);

          final errRes = _expectThreeModeEqual(_asMap(s3['err']), 's03.err');
          final errToks = _asMapList(errRes['tokens']);
          expect(errToks, hasLength(1));
          expect(errToks[0]['kind'], equals('uriAuth'));
          final err = _asMap(errRes['error']);
          expect(err['message'], contains('Unexpected character'));
          expect(err['start'], equals(19));
          expect(err['end'], equals(20));
          expect(err['line'], equals(1));
          expect(err['col'], equals(0));
          expect(err['text'], equals(':'));

          final ovRes = _expectThreeModeEqual(_asMap(s3['ov']), 's03.ov');
          expect(_asMapList(ovRes['tokens']), isEmpty);
          final ovErr = _asMap(ovRes['error']);
          expect(ovErr['start'], equals(13));
          expect(ovErr['end'], equals(39));
          expect(ovErr['line'], equals(0));
          expect(ovErr['col'], equals(13));
          expect(ovErr['text'], equals('99999999999999999999999999'));
        },
      );
    });

    // -----------------------------------------------------------------------
    // Scenario 4: SemVer 2.0.0 Lexer & Version Extractor
    // -----------------------------------------------------------------------
    group('Scenario 4: SemVer 2.0.0 Lexer & Version Extractor', () {
      test(
        'T4-04a: multi-line changelog SemVer 2.0.0 extraction with typed int tuples & nullable pre/build + 3-mode parity',
        () {
          _expectThreeModeArtifacts(batchA.generatedFiles, 'lib/s04_semver');

          final s4 = _asMap(reportA['s04']);
          final doc = _expectThreeModeEqual(_asMap(s4['doc']), 's04.doc');
          expect(doc['error'], isNull);

          final tokens = _asMapList(doc['tokens']);
          expect(tokens, hasLength(10));

          _expectTok(
            tokens[0],
            kind: 'version',
            start: 3,
            end: 9,
            data: <String, Object?>{
              'major': 1,
              'minor': 0,
              'patch': 0,
              'pre': null,
              'build': null,
            },
          );
          _expectTok(
            tokens[1],
            kind: 'note',
            start: 10,
            end: 27,
            data: <String, Object?>{'note': 'initial release'},
          );

          _expectTok(
            tokens[2],
            kind: 'version',
            start: 31,
            end: 44,
            data: <String, Object?>{
              'major': 2,
              'minor': 1,
              'patch': 0,
              'pre': 'alpha.1',
              'build': null,
            },
          );
          _expectTok(
            tokens[3],
            kind: 'note',
            start: 45,
            end: 54,
            data: <String, Object?>{'note': 'preview'},
          );

          _expectTok(
            tokens[4],
            kind: 'version',
            start: 58,
            end: 87,
            data: <String, Object?>{
              'major': 2,
              'minor': 1,
              'patch': 0,
              'pre': '0alpha.123-rc',
              'build': 'build.42',
            },
          );
          _expectTok(
            tokens[5],
            kind: 'note',
            start: 88,
            end: 99,
            data: <String, Object?>{'note': 'mixed pre'},
          );

          _expectTok(
            tokens[6],
            kind: 'version',
            start: 103,
            end: 130,
            data: <String, Object?>{
              'major': 3,
              'minor': 14,
              'patch': 0,
              'pre': 'rc.2',
              'build': 'exp.sha.5114f85',
            },
          );
          _expectTok(
            tokens[7],
            kind: 'note',
            start: 131,
            end: 142,
            data: <String, Object?>{'note': 'candidate'},
          );

          _expectTok(
            tokens[8],
            kind: 'version',
            start: 146,
            end: 166,
            data: <String, Object?>{
              'major': 0,
              'minor': 0,
              'patch': 0,
              'pre': null,
              'build': '20130313144700',
            },
          );
          _expectTok(
            tokens[9],
            kind: 'note',
            start: 167,
            end: 173,
            data: <String, Object?>{'note': 'zero'},
          );
        },
      );

      test(
        'T4-04b: malformed SemVer rejection via onUnmatched & 64-bit component overflow across all 3 modes',
        () {
          final s4 = _asMap(reportA['s04']);

          final badCases = _asMap(s4['bad']);
          for (final key in <String>[
            '01.2.3',
            '1.2',
            '1.2.3-01',
            '1.2.3.4',
            '1.2.3+',
          ]) {
            final res = _expectThreeModeEqual(
              _asMap(badCases[key]),
              's04.bad.$key',
            );
            expect(
              _asMapList(res['tokens']),
              isEmpty,
              reason: 'Expected no tokens for "$key"',
            );
            final err = _asMap(res['error']);
            expect(err['message'], contains('Unexpected character'));
            expect(err['start'], equals(0));
            expect(err['end'], equals(1));
            expect(err['line'], equals(0));
            expect(err['col'], equals(0));
          }

          final ovRes = _expectThreeModeEqual(_asMap(s4['ov']), 's04.ov');
          final ovErr = _asMap(ovRes['error']);
          expect(ovErr['start'], equals(2));
          expect(ovErr['end'], equals(25));
          expect(ovErr['line'], equals(0));
          expect(ovErr['col'], equals(2));
          expect(ovErr['text'], equals('99999999999999999999999'));
        },
      );
    });

    // -----------------------------------------------------------------------
    // Scenario 5: Arithmetic Calc & BigInt Expression Scanner
    // -----------------------------------------------------------------------
    group('Scenario 5: Arithmetic Calc & BigInt Expression Scanner', () {
      test(
        'T4-05a: multi-line arithmetic expression + operator ladder + comments + 100-digit BigInt + 3-mode parity',
        () {
          _expectThreeModeArtifacts(batchA.generatedFiles, 'lib/s05_calc');

          final s5 = _asMap(reportA['s05']);
          final doc = _expectThreeModeEqual(_asMap(s5['doc']), 's05.doc');
          expect(doc['error'], isNull);

          final tokens = _asMapList(doc['tokens']);
          expect(tokens, hasLength(33));

          final kinds = tokens.map((t) => t['kind'] as String).toList();
          expect(
            kinds,
            equals(<String>[
              'ident',
              'assign',
              'lparen',
              'int',
              'pow',
              'int',
              'add',
              'double',
              'rparen',
              'div',
              'int',
              'sub',
              'int',
              'ident',
              'assign',
              'ident',
              'ge',
              'int',
              'ne',
              'int',
              'eq',
              'int',
              'le',
              'int',
              'lt',
              'int',
              'gt',
              'int',
              'mul',
              'int',
              'ident',
              'assign',
              'bigInt',
            ]),
          );

          _expectTok(
            tokens[0],
            kind: 'ident',
            text: 'x',
            data: <String, Object?>{
              'name': 'x',
              'nameStart': 14,
              'nameEnd': 15,
            },
          );
          _expectTok(
            tokens[7],
            kind: 'double',
            data: <String, Object?>{'value': 350.0},
          );
          _expectTok(
            tokens[32],
            kind: 'bigInt',
            data: <String, Object?>{'big': '9876543210' * 10},
          );
        },
      );

      test(
        'T4-05b: 64-bit signed int boundary maxInt64 vs maxInt64+1 overflow, double Infinity & 100-digit BigInt across all 3 modes',
        () {
          final s5 = _asMap(reportA['s05']);
          final big100 = '9876543210' * 10;

          final boundary = _expectThreeModeEqual(
            _asMap(s5['boundary']),
            's05.boundary',
          );
          expect(boundary['error'], isNull);
          final bTokens = _asMapList(boundary['tokens']);
          expect(bTokens, hasLength(9));
          _expectTok(
            bTokens[2],
            kind: 'int',
            data: <String, Object?>{'value': 9223372036854775807},
          );
          _expectTok(
            bTokens[5],
            kind: 'double',
            data: <String, Object?>{'value': 'Infinity'},
          );
          _expectTok(
            bTokens[8],
            kind: 'bigInt',
            data: <String, Object?>{'big': big100},
          );

          final ovRes = _expectThreeModeEqual(_asMap(s5['ov']), 's05.ov');
          final ovTokens = _asMapList(ovRes['tokens']);
          expect(
            ovTokens.map((t) => t['kind']),
            equals(<String>['ident', 'assign', 'int', 'ident', 'assign']),
          );
          final ovErr = _asMap(ovRes['error']);
          expect(ovErr['start'], equals(10));
          expect(ovErr['end'], equals(29));
          expect(ovErr['line'], equals(1));
          expect(ovErr['col'], equals(4));
          expect(ovErr['text'], equals('9223372036854775808'));
        },
      );

      test(
        'T4-05c: unmatched operator character multi-line FileSpan error reporting across all 3 modes',
        () {
          final s5 = _asMap(reportA['s05']);

          final errRes = _expectThreeModeEqual(_asMap(s5['err']), 's05.err');
          final errTokens = _asMapList(errRes['tokens']);
          expect(
            errTokens.map((t) => t['kind']),
            equals(<String>[
              'ident',
              'assign',
              'int',
              'ident',
              'assign',
              'int',
            ]),
          );
          final err = _asMap(errRes['error']);
          expect(err['message'], contains('Unexpected character'));
          expect(err['start'], equals(12));
          expect(err['end'], equals(13));
          expect(err['line'], equals(1));
          expect(err['col'], equals(6));
          expect(err['text'], equals('@'));
        },
      );
    });

    // -----------------------------------------------------------------------
    // Scenario 6: Dart / C-like Source Code Tokenizer
    // -----------------------------------------------------------------------
    group('Scenario 6: Dart / C-like Source Code Tokenizer', () {
      test(
        'T4-06a: realistic Dart/C-like tokenization: keyword vs identifier prefix dominance, strings, comments, hex/float, ops + 3-mode parity',
        () {
          _expectThreeModeArtifacts(batchA.generatedFiles, 'lib/s06_dart_src');

          final s6 = _asMap(reportA['s06']);
          final doc = _expectThreeModeEqual(_asMap(s6['doc']), 's06.doc');
          expect(doc['error'], isNull);

          final tokens = _asMapList(doc['tokens']);
          expect(tokens, hasLength(112));

          _expectTok(
            tokens[0],
            kind: 'kwClass',
            start: 20,
            end: 25,
            text: 'class',
          );
          _expectTok(
            tokens[1],
            kind: 'ident',
            start: 26,
            end: 34,
            text: 'classify',
          );
          _expectTok(
            tokens[3],
            kind: 'kwFinal',
            start: 39,
            end: 44,
            text: 'final',
          );
          _expectTok(
            tokens[4],
            kind: 'ident',
            start: 45,
            end: 52,
            text: 'finally',
          );
          _expectTok(
            tokens[6],
            kind: 'hexInt',
            start: 55,
            end: 65,
            data: <String, Object?>{'value': 0xDEADBEEF},
          );
          _expectTok(
            tokens[24],
            kind: 'singleStr',
            data: <String, Object?>{'value': r"it\'s"},
          );
          _expectTok(
            tokens[29],
            kind: 'doubleStr',
            data: <String, Object?>{'value': r'a\"b'},
          );
          _expectTok(
            tokens[34],
            kind: 'rawSingleStr',
            data: <String, Object?>{'value': r'\n'},
          );
          _expectTok(
            tokens[39],
            kind: 'rawDoubleStr',
            data: <String, Object?>{'value': r'\t'},
          );
          _expectTok(
            tokens[41],
            kind: 'ident',
            start: 204,
            end: 213,
            text: 'returning',
          );
          _expectTok(tokens[43], kind: 'ident', text: 'iff');
          _expectTok(tokens[45], kind: 'ident', text: 'switcher');
          _expectTok(tokens[48], kind: 'kwIf', text: 'if');
          _expectTok(tokens[67], kind: 'kwFor', text: 'for');
          _expectTok(tokens[81], kind: 'kwWhile', text: 'while');
          _expectTok(tokens[94], kind: 'kwElse', text: 'else');
          _expectTok(tokens[96], kind: 'kwSwitch', text: 'switch');
          _expectTok(tokens[103], kind: 'kwReturn', text: 'return');
        },
      );

      test(
        'T4-06b: lazy SourceSpan error line/column/sourceUrl reporting & unclosed string error across all 3 modes',
        () {
          final s6 = _asMap(reportA['s06']);

          final err1Res = _expectThreeModeEqual(_asMap(s6['err1']), 's06.err1');
          final err1 = _asMap(err1Res['error']);
          expect(err1['url'], equals('package:demo/sample.dart'));
          expect(err1['message'], contains('Unexpected character'));
          expect(err1['start'], equals(37));
          expect(err1['end'], equals(38));
          expect(err1['line'], equals(2));
          expect(err1['col'], equals(12));
          expect(err1['text'], equals('@'));

          final err2Res = _expectThreeModeEqual(_asMap(s6['err2']), 's06.err2');
          final err2 = _asMap(err2Res['error']);
          expect(err2['message'], contains('Unexpected character'));
          expect(err2['start'], equals(10));
          expect(err2['end'], equals(11));
          expect(err2['line'], equals(0));
          expect(err2['col'], equals(10));
          expect(err2['text'], equals('"'));
        },
      );
    });
  });

  // =========================================================================
  // Batch B — Real-World Scenarios 7–11 (10 tests, 1 batched build_runner run)
  // =========================================================================
  group('Tier 4 Batch B — Scenarios 7–11 (Unicode, Log Sink, YAML, HTML, SQL)', () {
    late E2eTempPackageResult batchB;
    late Map<String, Object?> reportB;

    setUpAll(() async {
      batchB = await E2eWorkspacePaths.runTempBuildAndExecute(
        libFiles: _buildBatchBLibFiles(),
        entryMainDart: _batchBEntryMainDart,
      );
      expect(
        batchB.pubGetResult.succeeded,
        isTrue,
        reason: 'Batch B pub get failed:\n${batchB.pubGetResult}',
      );
      expect(
        batchB.buildResult.succeeded,
        isTrue,
        reason: 'Batch B build_runner failed:\n${batchB.buildResult}',
      );
      expect(
        batchB.runResult,
        isNotNull,
        reason: 'Batch B execution was skipped.',
      );
      expect(
        batchB.runResult!.succeeded,
        isTrue,
        reason: 'Batch B bin/main.dart failed:\n${batchB.runResult}',
      );
      reportB = _decodeMarkedReport(batchB.runResult!);
    });

    // -----------------------------------------------------------------------
    // Scenario 7: Multilingual Unicode / Emoji / CJK Text Tokenizer
    // -----------------------------------------------------------------------
    group('Scenario 7: Multilingual Unicode / Emoji / CJK Text Tokenizer', () {
      test(
        'T4-07a: mixed-script Unicode / CJK / astral emoji / /iu case folding tokenization + 3-mode parity + 15-bit table check',
        () {
          _expectThreeModeArtifacts(batchB.generatedFiles, 'lib/s07_unicode');

          final s7 = _asMap(reportB['s07']);
          final doc = _expectThreeModeEqual(_asMap(s7['doc']), 's07.doc');
          expect(doc['error'], isNull);

          final tokens = _asMapList(doc['tokens']);
          expect(tokens, hasLength(15));

          final expected = <(String, int, int, String)>[
            ('han', 0, 4, '漢字\u{20000}'),
            ('hiragana', 5, 9, 'ひらがな'),
            ('greek', 10, 18, 'Ελληνικά'),
            ('kwGreekSos', 19, 22, 'ΣΟΣ'),
            ('kwGreekSos', 23, 26, 'ςος'),
            ('kwKelvin', 27, 33, '\u212Aelvin'),
            ('kwFast', 34, 38, 'fa\u017Ft'),
            ('letter', 39, 46, '\u212Aelvins'),
            ('letter', 47, 52, 'Hello'),
            ('letter', 53, 57, 'café'),
            ('number', 58, 60, '42'),
            ('emoji', 61, 67, '😀🚀🔥'),
            ('punct', 67, 68, '!'),
            ('letter', 69, 71, 'ok'),
            ('punct', 71, 72, '.'),
          ];
          for (var i = 0; i < expected.length; i++) {
            final e = expected[i];
            _expectTok(
              tokens[i],
              kind: e.$1,
              start: e.$2,
              end: e.$3,
              text: e.$4,
            );
          }
        },
      );

      test(
        'T4-07b: lone lead/trail & reversed surrogate resilience without crash or infinite loop across all 3 modes',
        () {
          final s7 = _asMap(reportB['s07']);

          final loneLead = _expectThreeModeEqual(
            _asMap(s7['loneLead']),
            's07.loneLead',
          );
          final llToks = _asMapList(loneLead['tokens']);
          expect(llToks, hasLength(1));
          _expectTok(
            llToks[0],
            kind: 'letter',
            start: 0,
            end: 5,
            text: 'Hello',
          );
          final llErr = _asMap(loneLead['error']);
          expect(llErr['start'], equals(6));
          expect(llErr['end'], equals(7));
          expect(llErr['textCodeUnits'], equals(<int>[0xD83D]));

          final loneTrail = _expectThreeModeEqual(
            _asMap(s7['loneTrail']),
            's07.loneTrail',
          );
          final ltToks = _asMapList(loneTrail['tokens']);
          expect(ltToks, hasLength(1));
          _expectTok(ltToks[0], kind: 'letter', start: 0, end: 2, text: 'Hi');
          final ltErr = _asMap(loneTrail['error']);
          expect(ltErr['start'], equals(3));
          expect(ltErr['end'], equals(4));
          expect(ltErr['textCodeUnits'], equals(<int>[0xDE00]));

          final reversed = _expectThreeModeEqual(
            _asMap(s7['reversed']),
            's07.reversed',
          );
          expect(_asMapList(reversed['tokens']), isEmpty);
          final revErr = _asMap(reversed['error']);
          expect(revErr['start'], equals(0));
          expect(revErr['end'], equals(1));
          expect(revErr['textCodeUnits'], equals(<int>[0xDE00]));

          final astralThenLone = _expectThreeModeEqual(
            _asMap(s7['astralThenLone']),
            's07.astralThenLone',
          );
          final atlToks = _asMapList(astralThenLone['tokens']);
          expect(atlToks, hasLength(1));
          _expectTok(atlToks[0], kind: 'emoji', start: 0, end: 2, text: '😀');
          final atlErr = _asMap(astralThenLone['error']);
          expect(atlErr['start'], equals(2));
          expect(atlErr['end'], equals(3));
          expect(atlErr['textCodeUnits'], equals(<int>[0xD83D]));
        },
      );
    });

    // -----------------------------------------------------------------------
    // Scenario 8: Push/Sink Scanner<void> Structured Log Analyzer
    // -----------------------------------------------------------------------
    group('Scenario 8: Push/Sink Scanner<void> Structured Log Analyzer', () {
      test(
        'T4-08a: single-call Scanner<void> push/sink log aggregation, exact stats, sourceUrl & lazy FileSpan error locations + 3-mode parity',
        () {
          _expectThreeModeArtifacts(batchB.generatedFiles, 'lib/s08_log_sink');

          final s8 = _asMap(reportB['s08']);
          final doc = _expectThreeModeEqual(_asMap(s8['doc']), 's08.doc');
          expect(doc['error'], isNull);

          expect(doc['entryCount'], equals(4));
          expect(doc['infoCount'], equals(1));
          expect(doc['warnCount'], equals(1));
          expect(doc['errorCount'], equals(2));
          expect(doc['statusSum'], equals(1632));
          expect(doc['status5xxCount'], equals(2));
          expect(doc['totalLatencyMs'], equals(310.0));
          expect(
            doc['timestamps'],
            equals(<String>[
              '2026-11-17T00:01:02Z',
              '2026-11-17T00:01:03.500Z',
              '2026-11-17T00:01:04.125Z',
              '2026-11-17T00:01:05Z',
            ]),
          );
          expect(
            doc['kvCounts'],
            equals(<String, int>{
              'method': 4,
              'path': 4,
              'region': 1,
              'err': 2,
            }),
          );

          final errorSpans = _asMapList(doc['errorSpans']);
          expect(errorSpans, hasLength(2));
          expect(
            errorSpans[0],
            equals(<String, Object?>{
              'url': 'file:///var/log/api.log',
              'start': 197,
              'end': 202,
              'line': 2,
              'col': 25,
              'text': 'ERROR',
            }),
          );
          expect(
            errorSpans[1],
            equals(<String, Object?>{
              'url': 'file:///var/log/api.log',
              'start': 295,
              'end': 300,
              'line': 3,
              'col': 21,
              'text': 'ERROR',
            }),
          );
        },
      );

      test(
        'T4-08b: Scanner<void> malformed log line onUnmatched with partial streaming state preserved + status int overflow across all 3 modes',
        () {
          final s8 = _asMap(reportB['s08']);

          final errRes = _expectThreeModeEqual(_asMap(s8['err']), 's08.err');
          final err = _asMap(errRes['error']);
          expect(err['url'], equals('file:///var/log/bad.log'));
          expect(err['message'], contains('Unexpected character'));
          expect(err['start'], equals(72));
          expect(err['end'], equals(73));
          expect(err['line'], equals(1));
          expect(err['col'], equals(21));
          expect(err['text'], equals('@'));
          expect(errRes['entryCount'], equals(2));
          expect(errRes['infoCount'], equals(1));
          expect(errRes['statusSum'], equals(200));
          expect(errRes['totalLatencyMs'], equals(1.5));

          final ovRes = _expectThreeModeEqual(_asMap(s8['ov']), 's08.ov');
          final ovErr = _asMap(ovRes['error']);
          expect(ovErr['start'], equals(34));
          expect(ovErr['end'], equals(59));
          expect(ovErr['line'], equals(0));
          expect(ovErr['col'], equals(34));
          expect(ovErr['text'], equals('9999999999999999999999999'));
        },
      );
    });

    // -----------------------------------------------------------------------
    // Scenario 9: YAML Subset Key-Value & Scalar Scanner
    // -----------------------------------------------------------------------
    group('Scenario 9: YAML Subset Key-Value & Scalar Scanner', () {
      test(
        'T4-09a: multi-line YAML tokenization: multiLine ^ indentation, key(?=:) leaving :, scalars/types/comments + 3-mode parity',
        () {
          _expectThreeModeArtifacts(batchB.generatedFiles, 'lib/s09_yaml');

          final s9 = _asMap(reportB['s09']);
          final doc = _expectThreeModeEqual(_asMap(s9['doc']), 's09.doc');
          expect(doc['error'], isNull);

          final tokens = _asMapList(doc['tokens']);
          expect(tokens, hasLength(55));

          // Trailing lookahead handoff: `service` [9..16] immediately followed by `:` [16..17].
          _expectTok(
            tokens[1],
            kind: 'key',
            start: 9,
            end: 16,
            data: <String, Object?>{'key': 'service'},
          );
          _expectTok(tokens[2], kind: 'colon', start: 16, end: 17, text: ':');
          _expectTok(
            tokens[3],
            kind: 'plainScalar',
            start: 18,
            end: 29,
            data: <String, Object?>{'val': 'api-gateway'},
          );

          final indents = tokens.where((t) => t['kind'] == 'indent').toList();
          expect(
            indents
                .map((t) => (_asMap(t['data'])['spaces'] as String).length)
                .toList(),
            equals(<int>[2, 2, 2, 2, 2, 2, 2, 2, 4, 4]),
          );

          expect(
            tokens.any(
              (t) =>
                  t['kind'] == 'doubleQuoted' &&
                  _asMap(t['data'])['val'] == '0.0.0.0',
            ),
            isTrue,
          );
          expect(
            tokens.any(
              (t) => t['kind'] == 'int' && _asMap(t['data'])['val'] == 8080,
            ),
            isTrue,
          );
          expect(
            tokens.any(
              (t) => t['kind'] == 'float' && _asMap(t['data'])['val'] == 0.75,
            ),
            isTrue,
          );
          expect(tokens.any((t) => t['kind'] == 'boolTrue'), isTrue);
          expect(tokens.any((t) => t['kind'] == 'boolFalse'), isTrue);
          expect(tokens.any((t) => t['kind'] == 'nullVal'), isTrue);
          expect(
            tokens.any(
              (t) =>
                  t['kind'] == 'singleQuoted' &&
                  _asMap(t['data'])['val'] == "it''s ready",
            ),
            isTrue,
          );
          expect(tokens.where((t) => t['kind'] == 'seqDash'), hasLength(2));
          expect(
            tokens.any(
              (t) =>
                  t['kind'] == 'plainScalar' &&
                  _asMap(t['data'])['val'] == 'true_value',
            ),
            isTrue,
          );
        },
      );

      test(
        'T4-09b: YAML hyphenated keys vs negative int -42 vs plain scalar & invalid syntax error span across all 3 modes',
        () {
          final s9 = _asMap(reportB['s09']);

          final edge = _expectThreeModeEqual(_asMap(s9['edge']), 's09.edge');
          expect(edge['error'], isNull);
          final tokens = _asMapList(edge['tokens']);
          expect(
            tokens.map((t) => t['kind']).toList(),
            equals(<String>[
              'key',
              'colon',
              'int',
              'newline',
              'key',
              'colon',
              'plainScalar',
              'newline',
            ]),
          );
          expect(_asMap(tokens[0]['data'])['key'], equals('a-b_1'));
          expect(_asMap(tokens[2]['data'])['val'], equals(-42));
          expect(_asMap(tokens[4]['data'])['key'], equals('my-key'));
          expect(_asMap(tokens[6]['data'])['val'], equals('no-colon-here'));

          final errRes = _expectThreeModeEqual(_asMap(s9['err']), 's09.err');
          final err = _asMap(errRes['error']);
          expect(err['message'], contains('Unexpected character'));
          expect(err['start'], equals(15));
          expect(err['end'], equals(16));
          expect(err['line'], equals(1));
          expect(err['col'], equals(5));
          expect(err['text'], equals('@'));
        },
      );
    });

    // -----------------------------------------------------------------------
    // Scenario 10: HTML / XML Tag & Entity Tokenizer
    // -----------------------------------------------------------------------
    group('Scenario 10: HTML / XML Tag & Entity Tokenizer', () {
      test(
        'T4-10a: multi-line HTML/XML tokenization: tags, attrs, empty attr, multi-line comments, dotAll CDATA, entities + 3-mode parity',
        () {
          _expectThreeModeArtifacts(batchB.generatedFiles, 'lib/s10_html');

          final s10 = _asMap(reportB['s10']);
          final doc = _expectThreeModeEqual(_asMap(s10['doc']), 's10.doc');
          expect(doc['error'], isNull);

          final tokens = _asMapList(doc['tokens']);
          expect(tokens, hasLength(23));

          _expectTok(
            tokens[0],
            kind: 'comment',
            start: 0,
            end: 46,
            line: 0,
            col: 0,
            data: <String, Object?>{
              'body': ' multi-line\n  comment - with -- dashes ',
            },
          );
          _expectTok(
            tokens[1],
            kind: 'openTag',
            data: <String, Object?>{'tag': 'div'},
          );
          _expectTok(
            tokens[2],
            kind: 'attrDouble',
            data: <String, Object?>{'name': 'id', 'value': 'main'},
          );
          _expectTok(
            tokens[3],
            kind: 'attrSingle',
            data: <String, Object?>{'name': 'data-role', 'value': 'nav'},
          );
          _expectTok(tokens[4], kind: 'tagEnd', text: '>');
          _expectTok(
            tokens[5],
            kind: 'openTag',
            data: <String, Object?>{'tag': 'img'},
          );
          _expectTok(
            tokens[6],
            kind: 'attrDouble',
            data: <String, Object?>{'name': 'src', 'value': 'a.png'},
          );
          _expectTok(
            tokens[7],
            kind: 'attrDouble',
            data: <String, Object?>{'name': 'alt', 'value': ''},
          );
          _expectTok(tokens[8], kind: 'selfClose', text: '/>');

          _expectTok(
            tokens[12],
            kind: 'namedEntity',
            data: <String, Object?>{'entity': 'amp'},
          );
          _expectTok(
            tokens[13],
            kind: 'namedEntity',
            data: <String, Object?>{'entity': 'lt'},
          );
          _expectTok(
            tokens[14],
            kind: 'text',
            data: <String, Object?>{'text': 'world'},
          );
          _expectTok(
            tokens[15],
            kind: 'namedEntity',
            data: <String, Object?>{'entity': 'gt'},
          );
          _expectTok(
            tokens[16],
            kind: 'namedEntity',
            data: <String, Object?>{'entity': 'quot'},
          );
          _expectTok(
            tokens[17],
            kind: 'decEntity',
            data: <String, Object?>{'codePoint': 123},
          );
          _expectTok(
            tokens[18],
            kind: 'hexEntity',
            data: <String, Object?>{'hex': '1F600'},
          );

          _expectTok(
            tokens[20],
            kind: 'cdata',
            start: 169,
            end: 201,
            line: 5,
            col: 2,
            data: <String, Object?>{'cdata': 'raw\n  <text> & stuff'},
          );
          _expectTok(
            tokens[21],
            kind: 'comment',
            start: 204,
            end: 229,
            line: 7,
            col: 2,
          );
          _expectTok(
            tokens[22],
            kind: 'closeTag',
            start: 230,
            end: 236,
            line: 9,
            col: 0,
            data: <String, Object?>{'tag': 'div'},
          );
        },
      );

      test(
        'T4-10b: malformed stray & and unclosed <!-- error spans across all 3 modes',
        () {
          final s10 = _asMap(reportB['s10']);

          final err1Res = _expectThreeModeEqual(
            _asMap(s10['err1']),
            's10.err1',
          );
          final err1 = _asMap(err1Res['error']);
          expect(err1['message'], contains('Unexpected character'));
          expect(err1['start'], equals(5));
          expect(err1['end'], equals(6));
          expect(err1['line'], equals(0));
          expect(err1['col'], equals(5));
          expect(err1['text'], equals('&'));

          final err2Res = _expectThreeModeEqual(
            _asMap(s10['err2']),
            's10.err2',
          );
          final err2 = _asMap(err2Res['error']);
          expect(err2['message'], contains('Unexpected character'));
          expect(err2['start'], equals(10));
          expect(err2['end'], equals(11));
          expect(err2['line'], equals(1));
          expect(err2['col'], equals(0));
          expect(err2['text'], equals('<'));
        },
      );
    });

    // -----------------------------------------------------------------------
    // Scenario 11: SQL Lexical Scanner
    // -----------------------------------------------------------------------
    group('Scenario 11: SQL Lexical Scanner', () {
      test(
        'T4-11a: mixed-case SQL tokenization, prefix-conflict identifiers, quoted idents, escaped strings, ops & comments + 3-mode parity',
        () {
          _expectThreeModeArtifacts(batchB.generatedFiles, 'lib/s11_sql');

          final s11 = _asMap(reportB['s11']);
          final doc = _expectThreeModeEqual(_asMap(s11['doc']), 's11.doc');
          expect(doc['error'], isNull);

          final tokens = _asMapList(doc['tokens']);
          expect(tokens, hasLength(80));

          _expectTok(
            tokens[0],
            kind: 'kwSelect',
            start: 14,
            end: 20,
            text: 'select',
          );
          _expectTok(
            tokens[3],
            kind: 'ident',
            start: 23,
            end: 31,
            text: 'order_id',
          );
          _expectTok(
            tokens[7],
            kind: 'quotedIdent',
            start: 35,
            end: 46,
            data: <String, Object?>{'name': 'User Name'},
          );
          _expectTok(
            tokens[9],
            kind: 'ident',
            start: 48,
            end: 57,
            text: 'selection',
          );
          _expectTok(
            tokens[11],
            kind: 'ident',
            start: 59,
            end: 66,
            text: 'android',
          );
          _expectTok(
            tokens[13],
            kind: 'ident',
            start: 68,
            end: 72,
            text: 'byte',
          );
          _expectTok(
            tokens[15],
            kind: 'ident',
            start: 74,
            end: 80,
            text: 'format',
          );
          _expectTok(
            tokens[73],
            kind: 'stringLit',
            start: 274,
            end: 284,
            data: <String, Object?>{'val': "O''Brien"},
          );
          _expectTok(
            tokens[74],
            kind: 'kwOrder',
            start: 285,
            end: 290,
            text: 'order',
          );
          _expectTok(
            tokens[75],
            kind: 'kwBy',
            start: 291,
            end: 293,
            text: 'BY',
          );
          _expectTok(
            tokens[78],
            kind: 'ident',
            start: 296,
            end: 304,
            text: 'order_id',
          );
          _expectTok(tokens[79], kind: 'semi', start: 304, end: 305, text: ';');
        },
      );

      test(
        'T4-11b: SQL keyword case variants & unclosed string literal error span across all 3 modes',
        () {
          final s11 = _asMap(reportB['s11']);

          final edge = _expectThreeModeEqual(_asMap(s11['edge']), 's11.edge');
          expect(edge['error'], isNull);
          final tokens = _asMapList(edge['tokens']);
          expect(
            tokens.map((t) => '${t['kind']}:${t['text']}').toList(),
            equals(<String>[
              'kwSelect:Select',
              'ident:a',
              'kwFrom:FROM',
              'ident:b',
              'semi:;',
              'kwSelect:SELECT',
              'ident:c',
              'kwFrom:from',
              'ident:d',
              'semi:;',
            ]),
          );

          final errRes = _expectThreeModeEqual(_asMap(s11['err']), 's11.err');
          final err = _asMap(errRes['error']);
          expect(err['message'], contains('Unexpected character'));
          expect(err['start'], equals(34));
          expect(err['end'], equals(35));
          expect(err['line'], equals(2));
          expect(err['col'], equals(13));
          expect(err['text'], equals("'"));
        },
      );
    });
  });

  // =========================================================================
  // Scenario 12: End-to-End build_runner + build.yaml Override + CLI 6-Mode
  // =========================================================================
  group(
    'Scenario 12: End-to-End Package build_runner + build.yaml Mode Override + CLI 6-Mode Workflow',
    () {
      late E2eTempPackageResult buildCode;
      late E2eTempPackageResult buildTable;
      late E2eTempPackageResult buildRegexp;
      late Map<String, Object?> buildCodeReport;
      late Map<String, Object?> buildTableReport;
      late Map<String, Object?> buildRegexpReport;
      Directory? cliTempDir;

      setUpAll(() async {
        // Active overrides: source annotation intentionally contrasts with build.yaml mode!
        buildCode = await E2eWorkspacePaths.runTempBuildAndExecute(
          libFiles: <String, String>{
            'lib/tokens.dart': _sharedTokensDart,
            'lib/order_scanner.dart': _orderScannerSource(
              annotationMode: 'ScannerMode.table',
            ),
          },
          entryMainDart: _s12EntryMainDart,
          buildYamlContent: _s12BuildYaml('code'),
        );
        expect(
          buildCode.succeeded,
          isTrue,
          reason: 'Scenario 12 build_runner (mode: code) failed:\n$buildCode',
        );
        buildCodeReport = _decodeMarkedReport(buildCode.runResult!);

        buildTable = await E2eWorkspacePaths.runTempBuildAndExecute(
          libFiles: <String, String>{
            'lib/tokens.dart': _sharedTokensDart,
            'lib/order_scanner.dart': _orderScannerSource(
              annotationMode: 'ScannerMode.code',
            ),
          },
          entryMainDart: _s12EntryMainDart,
          buildYamlContent: _s12BuildYaml('table'),
        );
        expect(
          buildTable.succeeded,
          isTrue,
          reason: 'Scenario 12 build_runner (mode: table) failed:\n$buildTable',
        );
        buildTableReport = _decodeMarkedReport(buildTable.runResult!);

        buildRegexp = await E2eWorkspacePaths.runTempBuildAndExecute(
          libFiles: <String, String>{
            'lib/tokens.dart': _sharedTokensDart,
            'lib/order_scanner.dart': _orderScannerSource(
              annotationMode: 'ScannerMode.code',
            ),
          },
          entryMainDart: _s12EntryMainDart,
          buildYamlContent: _s12BuildYaml('regexp'),
        );
        expect(
          buildRegexp.succeeded,
          isTrue,
          reason:
              'Scenario 12 build_runner (mode: regexp) failed:\n$buildRegexp',
        );
        buildRegexpReport = _decodeMarkedReport(buildRegexp.runResult!);

        cliTempDir = await _createCliTempPackage(
          files: <String, String>{
            'lib/tokens.dart': _sharedTokensDart,
            'lib/order_scanner.dart': _orderScannerSource(
              annotationMode: 'ScannerMode.code',
            ),
            'bin/main.dart': _s12EntryMainDart,
          },
        );
      });

      tearDownAll(() async {
        final dir = cliTempDir;
        if (dir != null && dir.existsSync()) {
          await dir.delete(recursive: true);
        }
      });

      test(
        'T4-12a: build_runner + build.yaml global mode: code/table/regexp active overrides + 15-bit table check + dart format parity + 3-mode equivalence',
        () async {
          final codeGen = buildCode.generatedFiles['lib/order_scanner.g.dart'];
          final tableGen =
              buildTable.generatedFiles['lib/order_scanner.g.dart'];
          final regexpGen =
              buildRegexp.generatedFiles['lib/order_scanner.g.dart'];

          expect(codeGen, isNotNull);
          expect(tableGen, isNotNull);
          expect(regexpGen, isNotNull);

          // Verify each build.yaml override actively superseded the source annotation.
          expect(codeGen, isNot(contains('ScannerTable')));
          expect(codeGen, isNot(contains('RegExp(')));
          expectSurrogateSafe15BitDartTables(tableGen!);
          expect(regexpGen, contains('RegExp('));
          expect(regexpGen, isNot(contains('ScannerTable')));

          // All 3 generated .g.dart files must already match SDK `dart format`.
          await _expectDartFormatted(
            codeGen!,
            stdinName: 'order_scanner_code.g.dart',
            workingDirectory: cliTempDir!.path,
          );
          await _expectDartFormatted(
            tableGen,
            stdinName: 'order_scanner_table.g.dart',
            workingDirectory: cliTempDir!.path,
          );
          await _expectDartFormatted(
            regexpGen!,
            stdinName: 'order_scanner_regexp.g.dart',
            workingDirectory: cliTempDir!.path,
          );

          // 3-mode runtime equality & exact verified assertions.
          expect(buildTableReport, equals(buildCodeReport));
          expect(buildRegexpReport, equals(buildCodeReport));
          _expectS12ReportValid(buildCodeReport);
        },
      );

      test(
        'T4-12b: CLI dart run re2dart compile for all 6 modes (code/table/regexp/json/dot/mermaid) + validators + independent JSON IR execution parity',
        () async {
          const modeExtensions = <String, String>{
            'code': 'dart',
            'table': 'dart',
            'regexp': 'dart',
            'json': 'json',
            'dot': 'dot',
            'mermaid': 'mmd',
          };
          final outputs = <String, String>{};
          for (final mode in modeExtensions.keys) {
            final outRel = 'out_$mode.${modeExtensions[mode]!}';
            final res = await E2eWorkspacePaths.runRe2dartCli(
              <String>[
                'compile',
                'lib/order_scanner.dart',
                '--mode=$mode',
                '-o',
                outRel,
              ],
              workingDirectory: cliTempDir!.path,
            );
            expect(
              res.succeeded,
              isTrue,
              reason: 'CLI compile --mode=$mode failed:\n$res',
            );
            final outFile = File(p.join(cliTempDir!.path, outRel));
            expect(
              outFile.existsSync(),
              isTrue,
              reason: 'Missing output $outRel',
            );
            outputs[mode] = await outFile.readAsString();
          }

          final codeOut = outputs['code']!;
          expect(codeOut, contains(r'_$OrderScanner'));
          expect(codeOut, isNot(contains('ScannerTable')));
          expect(codeOut, isNot(contains('RegExp(')));

          final tableOut = outputs['table']!;
          expectSurrogateSafe15BitDartTables(tableOut);

          final regexpOut = outputs['regexp']!;
          expect(regexpOut, contains(r'_$OrderScanner'));
          expect(regexpOut, contains('RegExp('));

          final jsonOut = outputs['json']!;
          expectValidScannerIrJson(
            jsonOut,
            expectedRuleCount: 11,
            expectedUnicode: true,
            expectedMatchPolicy: 'longestMatch',
          );

          // Independently execute emitted JSON IR on s12Doc and compare 100% against build_runner tokens.
          final irTokens = <(int, int, int)>[];
          var pos = 0;
          while (pos < _s12Doc.length) {
            final m = interpretJsonIrString(
              jsonOut,
              _s12Doc,
              pos,
              stickySurrogateStepBack: false,
            );
            expect(m, isNotNull, reason: 'IR failed to match at pos=$pos');
            expect(
              m!.end,
              greaterThan(pos),
              reason: 'IR made zero progress at pos=$pos',
            );
            if (m.ruleId != 10) {
              irTokens.add((m.ruleId, m.start, m.end));
            }
            pos = m.end;
          }

          const kindToRuleId = <String, int>{
            'kwOrder': 0,
            'kwBuy': 1,
            'kwSell': 2,
            'label': 3,
            'colon': 4,
            'at': 5,
            'bigId': 6,
            'price': 7,
            'qty': 8,
            'sym': 9,
          };
          final expectedTokens = _asMapList(
            _asMap(buildCodeReport['doc'])['tokens'],
          );
          final expectedTuples = <(int, int, int)>[
            for (final t in expectedTokens)
              (
                kindToRuleId[t['kind'] as String]!,
                t['start'] as int,
                t['end'] as int,
              ),
          ];
          expect(irTokens, equals(expectedTuples));

          expectValidDotGraph(outputs['dot']!);
          expectValidMermaidDiagram(outputs['mermaid']!);
        },
      );

      test(
        'T4-12c: CLI dart run re2dart --mode=<code|table|regexp> generates runnable *.g.dart with 100% runtime parity against build_runner',
        () async {
          final genFile = File(
            p.join(cliTempDir!.path, 'lib', 'order_scanner.g.dart'),
          );
          try {
            for (final mode in <String>['code', 'table', 'regexp']) {
              final genRes = await E2eWorkspacePaths.runRe2dartCli(
                <String>['--mode=$mode', 'lib/order_scanner.dart'],
                workingDirectory: cliTempDir!.path,
              );
              expect(
                genRes.succeeded,
                isTrue,
                reason: 'CLI generate --mode=$mode failed:\n$genRes',
              );
              expect(
                genFile.existsSync(),
                isTrue,
                reason: 'Missing order_scanner.g.dart for $mode',
              );
              final genSource = await genFile.readAsString();

              if (mode == 'code') {
                expect(genSource, isNot(contains('ScannerTable')));
                expect(genSource, isNot(contains('RegExp(')));
              } else if (mode == 'table') {
                expectSurrogateSafe15BitDartTables(genSource);
              } else {
                expect(genSource, contains('RegExp('));
                expect(genSource, isNot(contains('ScannerTable')));
              }

              await _expectDartFormatted(
                genSource,
                stdinName: 'order_scanner.g.dart',
                workingDirectory: cliTempDir!.path,
              );

              final runProc = await Process.run(
                Platform.resolvedExecutable,
                <String>['run', '--enable-asserts', 'bin/main.dart'],
                workingDirectory: cliTempDir!.path,
                stdoutEncoding: utf8,
                stderrEncoding: utf8,
              );
              final runResult = E2eProcessResult(
                exitCode: runProc.exitCode,
                stdout: '${runProc.stdout}',
                stderr: '${runProc.stderr}',
              );
              expect(
                runResult.succeeded,
                isTrue,
                reason:
                    'Executing CLI-generated ($mode) order_scanner failed:\n$runResult',
              );
              final cliReport = _decodeMarkedReport(runResult);
              expect(
                cliReport,
                equals(buildCodeReport),
                reason:
                    'CLI --mode=$mode runtime output diverged from build_runner baseline',
              );
            }
          } finally {
            if (genFile.existsSync()) {
              await genFile.delete();
            }
          }
        },
      );

      test(
        'T4-12d: CLI dart run re2dart --check passes when fresh, fails on drift, and recovers after regeneration',
        () async {
          final genFile = File(
            p.join(cliTempDir!.path, 'lib', 'order_scanner.g.dart'),
          );
          try {
            final gen1 = await E2eWorkspacePaths.runRe2dartCli(
              <String>['lib/order_scanner.dart'],
              workingDirectory: cliTempDir!.path,
            );
            expect(
              gen1.succeeded,
              isTrue,
              reason: 'Initial CLI generate failed:\n$gen1',
            );

            final checkPass1 = await E2eWorkspacePaths.runRe2dartCli(
              <String>['--check', 'lib/order_scanner.dart'],
              workingDirectory: cliTempDir!.path,
            );
            expect(
              checkPass1.succeeded,
              isTrue,
              reason: 'CLI --check should exit 0 on fresh output:\n$checkPass1',
            );

            await genFile.writeAsString(
              '// intentional drift\n',
              mode: FileMode.append,
            );

            final checkFail = await E2eWorkspacePaths.runRe2dartCli(
              <String>['--check', 'lib/order_scanner.dart'],
              workingDirectory: cliTempDir!.path,
            );
            expect(
              checkFail.succeeded,
              isFalse,
              reason: 'CLI --check must exit non-zero after drift:\n$checkFail',
            );

            final regen = await E2eWorkspacePaths.runRe2dartCli(
              <String>['lib/order_scanner.dart'],
              workingDirectory: cliTempDir!.path,
            );
            expect(
              regen.succeeded,
              isTrue,
              reason: 'CLI regenerate failed:\n$regen',
            );

            final checkPass2 = await E2eWorkspacePaths.runRe2dartCli(
              <String>['--check', 'lib/order_scanner.dart'],
              workingDirectory: cliTempDir!.path,
            );
            expect(
              checkPass2.succeeded,
              isTrue,
              reason:
                  'CLI --check must exit 0 after regeneration:\n$checkPass2',
            );
          } finally {
            if (genFile.existsSync()) {
              await genFile.delete();
            }
          }
        },
      );
    },
  );
}

// ===========================================================================
// Assertion, Decode, Formatting & Temp-Package Helpers
// ===========================================================================

Map<String, Object?> _asMap(Object? value) {
  expect(value, isA<Map<String, Object?>>());
  return value as Map<String, Object?>;
}

List<Map<String, Object?>> _asMapList(Object? value) {
  expect(value, isA<List<Object?>>());
  return <Map<String, Object?>>[
    for (final item in value as List<Object?>) _asMap(item),
  ];
}

Map<String, Object?> _decodeMarkedReport(E2eProcessResult runResult) {
  final lines = const LineSplitter().convert(runResult.stdout);
  for (final line in lines) {
    if (line.startsWith(_jsonMarker)) {
      final payload = line.substring(_jsonMarker.length);
      return jsonDecode(payload) as Map<String, Object?>;
    }
  }
  fail(
    'Missing $_jsonMarker payload line in stdout.\n'
    'STDOUT:\n${runResult.stdout}\nSTDERR:\n${runResult.stderr}',
  );
}

void _expectThreeModeArtifacts(
  Map<String, String> generatedFiles,
  String stem,
) {
  final codeOut = generatedFiles['${stem}_code.g.dart'];
  final tableOut = generatedFiles['${stem}_table.g.dart'];
  final regexpOut = generatedFiles['${stem}_regexp.g.dart'];
  expect(codeOut, isNotNull, reason: 'Missing ${stem}_code.g.dart');
  expect(tableOut, isNotNull, reason: 'Missing ${stem}_table.g.dart');
  expect(regexpOut, isNotNull, reason: 'Missing ${stem}_regexp.g.dart');
  expect(codeOut, isNot(contains('ScannerTable')));
  expect(codeOut, isNot(contains('RegExp(')));
  expectSurrogateSafe15BitDartTables(tableOut!);
  expect(regexpOut, contains('RegExp('));
  expect(regexpOut, isNot(contains('ScannerTable')));
}

Map<String, Object?> _expectThreeModeEqual(
  Map<String, Object?> byMode,
  String label,
) {
  final code = _asMap(byMode['code']);
  final table = _asMap(byMode['table']);
  final regexp = _asMap(byMode['regexp']);
  expect(
    code['crash'],
    isNull,
    reason: '$label: code mode crashed:\n${code['crash']}',
  );
  expect(
    table['crash'],
    isNull,
    reason: '$label: table mode crashed:\n${table['crash']}',
  );
  expect(
    regexp['crash'],
    isNull,
    reason: '$label: regexp mode crashed:\n${regexp['crash']}',
  );
  expect(
    table,
    equals(code),
    reason: '$label: table mode diverged from code mode',
  );
  expect(
    regexp,
    equals(code),
    reason: '$label: regexp mode diverged from code mode',
  );
  return code;
}

void _expectTok(
  Map<String, Object?> tok, {
  required String kind,
  int? start,
  int? end,
  int? line,
  int? col,
  String? text,
  Map<String, Object?>? data,
}) {
  expect(tok['kind'], equals(kind), reason: 'Unexpected token kind: $tok');
  if (start != null) {
    expect(tok['start'], equals(start), reason: 'start mismatch: $tok');
  }
  if (end != null) {
    expect(tok['end'], equals(end), reason: 'end mismatch: $tok');
  }
  if (line != null) {
    expect(tok['line'], equals(line), reason: 'line mismatch: $tok');
  }
  if (col != null) {
    expect(tok['col'], equals(col), reason: 'col mismatch: $tok');
  }
  if (text != null) {
    expect(tok['text'], equals(text), reason: 'text mismatch: $tok');
  }
  if (data != null) {
    final actualData = _asMap(tok['data']);
    for (final entry in data.entries) {
      expect(
        actualData[entry.key],
        equals(entry.value),
        reason: 'data[${entry.key}] mismatch: $tok',
      );
    }
  }
}

void _expectS12ReportValid(Map<String, Object?> report) {
  final doc = _asMap(report['doc']);
  expect(doc['error'], isNull);
  final tokens = _asMapList(doc['tokens']);
  expect(tokens, hasLength(18));

  final expected = <(String, int, int, String)>[
    ('kwOrder', 8, 13, 'order'),
    ('label', 14, 16, 'id'),
    ('colon', 16, 17, ':'),
    ('bigId', 18, 49, '123456789012345678901234567890n'),
    ('kwBuy', 50, 53, 'BUY'),
    ('sym', 54, 58, 'AAPL'),
    ('qty', 59, 61, '25'),
    ('at', 62, 63, '@'),
    ('price', 64, 70, '189.50'),
    ('kwOrder', 71, 76, 'ORDER'),
    ('label', 77, 79, 'id'),
    ('colon', 79, 80, ':'),
    ('bigId', 81, 84, '99n'),
    ('kwSell', 85, 89, 'sell'),
    ('sym', 90, 100, 'order_book'),
    ('qty', 101, 103, '10'),
    ('at', 104, 105, '@'),
    ('price', 106, 111, '42.25'),
  ];
  for (var i = 0; i < expected.length; i++) {
    final e = expected[i];
    _expectTok(tokens[i], kind: e.$1, start: e.$2, end: e.$3, text: e.$4);
  }
  expect(
    _asMap(tokens[3]['data'])['id'],
    equals('123456789012345678901234567890'),
  );
  expect(_asMap(tokens[6]['data'])['qty'], equals(25));
  expect(_asMap(tokens[8]['data'])['price'], equals(189.5));
  expect(_asMap(tokens[12]['data'])['id'], equals('99'));
  expect(_asMap(tokens[15]['data'])['qty'], equals(10));
  expect(_asMap(tokens[17]['data'])['price'], equals(42.25));

  final ov = _asMap(report['ov']);
  final ovErr = _asMap(ov['error']);
  expect(ovErr['start'], equals(15));
  expect(ovErr['end'], equals(40));
  expect(ovErr['line'], equals(0));
  expect(ovErr['col'], equals(15));
  expect(ovErr['text'], equals('9999999999999999999999999'));

  final err = _asMap(_asMap(report['err'])['error']);
  expect(err['message'], contains('Unexpected character'));
  expect(err['start'], equals(25));
  expect(err['end'], equals(26));
  expect(err['line'], equals(1));
  expect(err['col'], equals(0));
  expect(err['text'], equals(r'$'));
}

Future<void> _expectDartFormatted(
  String dartCode, {
  String stdinName = 'out.dart',
  String? workingDirectory,
}) async {
  final proc = await Process.start(
    Platform.resolvedExecutable,
    <String>['format', '--output=show', '--stdin-name=$stdinName'],
    workingDirectory: workingDirectory,
  );
  final stdoutFuture = proc.stdout.transform(utf8.decoder).join();
  final stderrFuture = proc.stderr.transform(utf8.decoder).join();
  proc.stdin.write(dartCode);
  await proc.stdin.close();
  final stdoutText = await stdoutFuture;
  final stderrText = await stderrFuture;
  final exitCode = await proc.exitCode;
  expect(
    exitCode,
    equals(0),
    reason: 'dart format failed on $stdinName (exit $exitCode):\n$stderrText',
  );
  expect(
    dartCode.replaceAll('\r\n', '\n'),
    equals(stdoutText.replaceAll('\r\n', '\n')),
    reason: '$stdinName is not formatted identically to SDK dart format',
  );
}

Future<Directory> _createCliTempPackage({
  required Map<String, String> files,
}) async {
  final tempDir = await Directory.systemTemp.createTemp('re2dart_e2e_t4_cli_');
  try {
    final re2dartPathJson = jsonEncode(E2eWorkspacePaths.re2dartPackageDir);
    final pubspec =
        '''
name: ${E2eWorkspacePaths.tempPackageName}
publish_to: none

environment:
  sdk: ^3.11.0

dependencies:
  re2dart:
    path: $re2dartPathJson
  source_span: ^1.10.2
''';
    await File(p.join(tempDir.path, 'pubspec.yaml')).writeAsString(pubspec);
    for (final entry in files.entries) {
      final f = File(p.join(tempDir.path, entry.key));
      await f.parent.create(recursive: true);
      await f.writeAsString(entry.value);
    }

    var pubGet = await Process.run(
      Platform.resolvedExecutable,
      <String>['pub', 'get', '--offline'],
      workingDirectory: tempDir.path,
      stdoutEncoding: utf8,
      stderrEncoding: utf8,
    );
    if (pubGet.exitCode != 0) {
      pubGet = await Process.run(
        Platform.resolvedExecutable,
        <String>['pub', 'get'],
        workingDirectory: tempDir.path,
        stdoutEncoding: utf8,
        stderrEncoding: utf8,
      );
    }
    expect(
      pubGet.exitCode,
      equals(0),
      reason:
          'CLI temp package pub get failed:\n${pubGet.stdout}\n${pubGet.stderr}',
    );
    return tempDir;
  } catch (_) {
    if (tempDir.existsSync()) {
      await tempDir.delete(recursive: true);
    }
    rethrow;
  }
}

// ===========================================================================
// Embedded Scanner Templates (Classic Dart ^3.11.0, Zero Primary Constructors)
// ===========================================================================

String _scannerFile({
  required String partFileName,
  required String className,
  required String modeExpr,
  required String tokenType,
  required String body,
  bool unicode = true,
  bool importSourceSpan = false,
  String extraImports = "import 'tokens.dart';\n",
}) {
  final spanImport = importSourceSpan
      ? "import 'package:source_span/source_span.dart';\n"
      : '';
  return '''
import 'package:re2dart/re2dart.dart';
$spanImport$extraImports
part '$partFileName';

@ScannerConfig(mode: $modeExpr, unicode: $unicode)
abstract class $className extends Scanner<$tokenType> {
  factory $className(String source, {Uri? sourceUrl}) = _\$$className;
  $className._(super.source, {super.sourceUrl});

$body
}
''';
}

void _addThreeModeScanners(
  Map<String, String> files, {
  required String stem,
  required String baseClass,
  required String tokenType,
  required String body,
  bool unicode = true,
  bool importSourceSpan = false,
  String extraImports = "import 'tokens.dart';\n",
}) {
  const modes = <(String, String, String)>[
    ('code', 'Code', 'ScannerMode.code'),
    ('table', 'Table', 'ScannerMode.table'),
    ('regexp', 'Regexp', 'ScannerMode.regexp'),
  ];
  for (final m in modes) {
    files['lib/${stem}_${m.$1}.dart'] = _scannerFile(
      partFileName: '${stem}_${m.$1}.g.dart',
      className: '$baseClass${m.$2}',
      modeExpr: m.$3,
      tokenType: tokenType,
      body: body,
      unicode: unicode,
      importSourceSpan: importSourceSpan,
      extraImports: extraImports,
    );
  }
}

const _sharedTokensDart = r'''
import 'package:re2dart/re2dart.dart';
import 'package:source_span/source_span.dart';

Object? encodeJsonDouble(double value) {
  if (value.isNaN) return 'NaN';
  if (value.isInfinite) return value.isNegative ? '-Infinity' : 'Infinity';
  return value;
}

bool _containsSurrogateCodeUnit(String text) {
  for (var i = 0; i < text.length; i++) {
    final u = text.codeUnitAt(i);
    if (u >= 0xD800 && u <= 0xDFFF) return true;
  }
  return false;
}

final class Tok {
  const Tok(
    this.kind,
    this.span, [
    this.data = const <String, Object?>{},
  ]);

  final String kind;
  final FileSpan span;
  final Map<String, Object?> data;

  Map<String, Object?> toJson() => <String, Object?>{
    'kind': kind,
    'start': span.start.offset,
    'end': span.end.offset,
    'line': span.start.line,
    'col': span.start.column,
    'url': span.sourceUrl?.toString(),
    'text': span.text,
    'data': data,
  };
}

Map<String, Object?> serializeSpanError(SourceSpanFormatException e) {
  final span = e.span;
  final rawText = span?.text;
  final hasSurrogate = rawText != null && _containsSurrogateCodeUnit(rawText);
  return <String, Object?>{
    'error': true,
    'message': e.message,
    'url': span?.sourceUrl?.toString(),
    'start': span?.start.offset,
    'end': span?.end.offset,
    'line': span?.start.line,
    'col': span?.start.column,
    'textCodeUnits': rawText?.codeUnits.toList(),
    'text': hasSurrogate ? null : rawText,
  };
}

Map<String, Object?> drainPull(Scanner<Tok> scanner) {
  final items = <Map<String, Object?>>[];
  Map<String, Object?>? err;
  String? crash;
  try {
    while (true) {
      final t = scanner.scan();
      if (t == null) break;
      items.add(t.toJson());
    }
  } on SourceSpanFormatException catch (e) {
    err = serializeSpanError(e);
  } catch (e, st) {
    crash = '$e\n$st';
  }
  return <String, Object?>{
    'tokens': items,
    'error': err,
    if (crash != null) 'crash': crash,
  };
}
''';

// ---------------------------------------------------------------------------
// Batch A Scanner Rule Bodies (Scenarios 1–6)
// ---------------------------------------------------------------------------

const _s01JsonBody = r'''
  @ScanRule(r'"(?<raw>(?:[^"\\\x00-\x1F]|\\(?:["\\/bfnrt]|u[0-9a-fA-F]{4}))*)"')
  Tok _string(String raw) => Tok('string', match, <String, Object?>{'raw': raw});

  @ScanRule(r'(?<value>-?(?:0|[1-9][0-9]*)(?:\.[0-9]+(?:[eE][+-]?[0-9]+)?|[eE][+-]?[0-9]+))')
  Tok _float(double value) => Tok('float', match, <String, Object?>{'value': encodeJsonDouble(value)});

  @ScanRule(r'(?<value>-?(?:0|[1-9][0-9]*))')
  Tok _integer(int value) => Tok('int', match, <String, Object?>{'value': value});

  @ScanRule.string('true')
  Tok _true() => Tok('true', match);

  @ScanRule.string('false')
  Tok _false() => Tok('false', match);

  @ScanRule.string('null')
  Tok _null() => Tok('null', match);

  @ScanRule.string('{')
  Tok _lbrace() => Tok('lbrace', match);

  @ScanRule.string('}')
  Tok _rbrace() => Tok('rbrace', match);

  @ScanRule.string('[')
  Tok _lbracket() => Tok('lbracket', match);

  @ScanRule.string(']')
  Tok _rbracket() => Tok('rbracket', match);

  @ScanRule.string(':')
  Tok _colon() => Tok('colon', match);

  @ScanRule.string(',')
  Tok _comma() => Tok('comma', match);

  @ScanRule(r'[ \t\r\n]+')
  void _ws() {}
''';

const _s02MarkdownBody = r'''
  @ScanRule(r'^(?<hashes>#{1,6})[ \t]+', multiLine: true)
  Tok _atxHeading(String hashes) => Tok('atxHeading', match, <String, Object?>{'hashes': hashes});

  @ScanRule(r'^(?<fence>`{3,}|~{3,})(?<info>[a-zA-Z0-9_+-]+)(?=\r?\n|$)', multiLine: true)
  Tok _fencedCodeOpen(String fence, String info) =>
      Tok('fencedCodeOpen', match, <String, Object?>{'fence': fence, 'info': info});

  @ScanRule(r'^(?<fence>`{3,}|~{3,})(?=\r?\n|$)', multiLine: true)
  Tok _fencedCodeClose(String fence) => Tok('fencedCodeClose', match, <String, Object?>{'fence': fence});

  @ScanRule(r'^(?:---+|\*\*\*+|___+)(?=\r?\n|$)', multiLine: true)
  Tok _thematicBreak() => Tok('thematicBreak', match);

  @ScanRule(r'^>[ \t]?', multiLine: true)
  Tok _blockquote() => Tok('blockquote', match);

  @ScanRule(r'^[ \t]*[-+*][ \t]+', multiLine: true)
  Tok _unorderedList() => Tok('unorderedList', match);

  @ScanRule(r'^[ \t]*(?<num>[0-9]{1,9})[.)][ \t]+', multiLine: true)
  Tok _orderedList(int num) => Tok('orderedList', match, <String, Object?>{'num': num});

  @ScanRule(r'!\[(?<alt>[^\]\r\n]*)\]\((?<url>[^)\s\r\n]+)\)')
  Tok _image(String alt, String url) => Tok('image', match, <String, Object?>{'alt': alt, 'url': url});

  @ScanRule(r'\[(?<label>[^\]\r\n]+)\]\((?<url>[^)\s\r\n]+)\)')
  Tok _link(String label, String url) => Tok('link', match, <String, Object?>{'label': label, 'url': url});

  @ScanRule(r'<(?<href>https?://[^>\s\r\n]+)>')
  Tok _autolink(String href) => Tok('autolink', match, <String, Object?>{'href': href});

  @ScanRule(r'`(?<code>[^`\r\n]+)`')
  Tok _inlineCode(String code) => Tok('inlineCode', match, <String, Object?>{'code': code});

  @ScanRule(r'\*\*|__')
  Tok _strong() => Tok('strong', match);

  @ScanRule(r'\*|_')
  Tok _emphasis() => Tok('emphasis', match);

  @ScanRule.string('~~')
  Tok _strikethrough() => Tok('strikethrough', match);

  @ScanRule(r'\\(?<ch>[\\`*_{}\[\]()#+\-.!>~|])')
  Tok _escapedChar(String ch) => Tok('escapedChar', match, <String, Object?>{'ch': ch});

  @ScanRule(r'  +(?=\r?\n)')
  Tok _hardBreak() => Tok('hardBreak', match);

  @ScanRule(r'\r?\n')
  Tok _newline() => Tok('newline', match);

  @ScanRule(r'[ \t]+')
  Tok _whitespace() => Tok('whitespace', match);

  @ScanRule(r'[^\s\\`*_~!\[\]<>]+|[!\[\]<>~]')
  Tok _text() => Tok('text', match);
''';

const _s03UriBody = r'''
  @ScanRule(r"(?<scheme>[a-zA-Z][a-zA-Z0-9+.-]*)://(?:(?<userinfo>(?:[a-zA-Z0-9._~-]|%[0-9a-fA-F]{2})+)@)?(?<host>[a-zA-Z0-9.-]+)(?::(?<port>[0-9]+))?(?<path>(?:/(?:[a-zA-Z0-9._~:@!$&'()*+,;=/-]|%[0-9a-fA-F]{2})*)?)(?:\?(?<query>(?:[a-zA-Z0-9._~:/?@!$&'()*+,;=-]|%[0-9a-fA-F]{2})*))?(?:#(?<fragment>(?:[a-zA-Z0-9._~:/?@!$&'()*+,;=-]|%[0-9a-fA-F]{2})*))?")
  Tok _uriAuth(
    String scheme,
    String? userinfo,
    String host,
    int? port,
    String path,
    String? query,
    String? fragment,
  ) => Tok('uriAuth', match, <String, Object?>{
    'scheme': scheme,
    'userinfo': userinfo,
    'host': host,
    'port': port,
    'path': path,
    'query': query,
    'fragment': fragment,
  });

  @ScanRule(r"(?<scheme>[a-zA-Z][a-zA-Z0-9+.-]*):(?<opaque>(?:[a-zA-Z0-9._~:@!$&'()*+,;=-]|%[0-9a-fA-F]{2})+)(?:\?(?<query>(?:[a-zA-Z0-9._~:/?@!$&'()*+,;=-]|%[0-9a-fA-F]{2})*))?(?:#(?<fragment>(?:[a-zA-Z0-9._~:/?@!$&'()*+,;=-]|%[0-9a-fA-F]{2})*))?")
  Tok _uriOpaque(
    String scheme,
    String opaque,
    String? query,
    String? fragment,
  ) => Tok('uriOpaque', match, <String, Object?>{
    'scheme': scheme,
    'opaque': opaque,
    'query': query,
    'fragment': fragment,
  });

  @ScanRule(r'#[^\r\n]*')
  void _comment() {}

  @ScanRule(r'[ \t\r\n]+')
  void _ws() {}
''';

const _s04SemverBody = r'''
  @ScanRule(
    r'v?(?<major>0|[1-9][0-9]*)\.(?<minor>0|[1-9][0-9]*)\.(?<patch>0|[1-9][0-9]*)(?:-(?<pre>(?:[0-9]*[a-zA-Z-][0-9a-zA-Z-]*|0|[1-9][0-9]*)(?:\.(?:[0-9]*[a-zA-Z-][0-9a-zA-Z-]*|0|[1-9][0-9]*))*))?(?:\+(?<build>[0-9a-zA-Z-]+(?:\.[0-9a-zA-Z-]+)*))?(?=$|[\s,;)])',
    multiLine: true,
  )
  Tok _version(
    int major,
    int minor,
    int patch,
    String? pre,
    String? build,
  ) => Tok('version', match, <String, Object?>{
    'major': major,
    'minor': minor,
    'patch': patch,
    'pre': pre,
    'build': build,
  });

  @ScanRule(r'##[ \t]*')
  void _header() {}

  @ScanRule(r'-[ \t]+(?<note>[a-zA-Z][a-zA-Z0-9 ]*)')
  Tok _note(String note) => Tok('note', match, <String, Object?>{'note': note});

  @ScanRule(r'[ \t\r\n,;]+')
  void _ws() {}
''';

const _s05CalcBody = r'''
  @ScanRule(r'(?<value>[0-9]+)n')
  Tok _bigInt(BigInt value) => Tok('bigInt', match, <String, Object?>{'big': value.toString()});

  @ScanRule(r'(?<value>[0-9]+(?:\.[0-9]+(?:[eE][+-]?[0-9]+)?|[eE][+-]?[0-9]+))')
  Tok _double(double value) => Tok('double', match, <String, Object?>{'value': encodeJsonDouble(value)});

  @ScanRule(r'(?<value>[0-9]+)')
  Tok _int(int value) => Tok('int', match, <String, Object?>{'value': value});

  @ScanRule.string('**')
  Tok _pow() => Tok('pow', match);

  @ScanRule.string('<=')
  Tok _le() => Tok('le', match);

  @ScanRule.string('>=')
  Tok _ge() => Tok('ge', match);

  @ScanRule.string('==')
  Tok _eq() => Tok('eq', match);

  @ScanRule.string('!=')
  Tok _ne() => Tok('ne', match);

  @ScanRule.string('*')
  Tok _mul() => Tok('mul', match);

  @ScanRule.string('/')
  Tok _div() => Tok('div', match);

  @ScanRule.string('+')
  Tok _add() => Tok('add', match);

  @ScanRule.string('-')
  Tok _sub() => Tok('sub', match);

  @ScanRule.string('<')
  Tok _lt() => Tok('lt', match);

  @ScanRule.string('>')
  Tok _gt() => Tok('gt', match);

  @ScanRule.string('(')
  Tok _lparen() => Tok('lparen', match);

  @ScanRule.string(')')
  Tok _rparen() => Tok('rparen', match);

  @ScanRule.string('=')
  Tok _assign() => Tok('assign', match);

  @ScanRule(r'(?<name>[a-zA-Z_][a-zA-Z0-9_]*)')
  Tok _ident(FileSpan name) => Tok('ident', match, <String, Object?>{
    'name': name.text,
    'nameStart': name.start.offset,
    'nameEnd': name.end.offset,
  });

  @ScanRule(r'(?:#|//)[^\r\n]*')
  void _comment() {}

  @ScanRule(r'[ \t\r\n]+')
  void _ws() {}
''';

const _s06DartSrcBody = r'''
  @ScanRule.string('class')
  Tok _kwClass() => Tok('kwClass', match);

  @ScanRule.string('final')
  Tok _kwFinal() => Tok('kwFinal', match);

  @ScanRule.string('return')
  Tok _kwReturn() => Tok('kwReturn', match);

  @ScanRule.string('if')
  Tok _kwIf() => Tok('kwIf', match);

  @ScanRule.string('else')
  Tok _kwElse() => Tok('kwElse', match);

  @ScanRule.string('for')
  Tok _kwFor() => Tok('kwFor', match);

  @ScanRule.string('while')
  Tok _kwWhile() => Tok('kwWhile', match);

  @ScanRule.string('switch')
  Tok _kwSwitch() => Tok('kwSwitch', match);

  @ScanRule(r"r'(?<value>[^'\r\n]*)'")
  Tok _rawSingleStr(String value) => Tok('rawSingleStr', match, <String, Object?>{'value': value});

  @ScanRule(r'r"(?<value>[^"\r\n]*)"')
  Tok _rawDoubleStr(String value) => Tok('rawDoubleStr', match, <String, Object?>{'value': value});

  @ScanRule(r"'(?<value>(?:[^'\\\r\n]|\\[^\r\n])*)'")
  Tok _singleStr(String value) => Tok('singleStr', match, <String, Object?>{'value': value});

  @ScanRule(r'"(?<value>(?:[^"\\\r\n]|\\[^\r\n])*)"')
  Tok _doubleStr(String value) => Tok('doubleStr', match, <String, Object?>{'value': value});

  @ScanRule(r'(?<value>0[xX][0-9a-fA-F]+)')
  Tok _hexInt(int value) => Tok('hexInt', match, <String, Object?>{'value': value});

  @ScanRule(r'(?<value>[0-9]+(?:\.[0-9]+(?:[eE][+-]?[0-9]+)?|[eE][+-]?[0-9]+))')
  Tok _float(double value) => Tok('float', match, <String, Object?>{'value': encodeJsonDouble(value)});

  @ScanRule(r'(?<value>[0-9]+)')
  Tok _decInt(int value) => Tok('decInt', match, <String, Object?>{'value': value});

  @ScanRule(r'//[^\r\n]*')
  void _lineComment() {}

  @ScanRule(r'/\*(?:[^*]|\*+[^*/])*\*+/')
  void _blockComment() {}

  @ScanRule.string('==')
  Tok _eq() => Tok('eq', match);

  @ScanRule.string('!=')
  Tok _ne() => Tok('ne', match);

  @ScanRule.string('<=')
  Tok _le() => Tok('le', match);

  @ScanRule.string('>=')
  Tok _ge() => Tok('ge', match);

  @ScanRule.string('&&')
  Tok _and() => Tok('and', match);

  @ScanRule.string('||')
  Tok _or() => Tok('or', match);

  @ScanRule.string('=>')
  Tok _arrow() => Tok('arrow', match);

  @ScanRule.string('++')
  Tok _inc() => Tok('inc', match);

  @ScanRule.string('--')
  Tok _dec() => Tok('dec', match);

  @ScanRule.string('=')
  Tok _assign() => Tok('assign', match);

  @ScanRule.string('<')
  Tok _lt() => Tok('lt', match);

  @ScanRule.string('>')
  Tok _gt() => Tok('gt', match);

  @ScanRule.string('+')
  Tok _add() => Tok('add', match);

  @ScanRule.string('-')
  Tok _sub() => Tok('sub', match);

  @ScanRule.string('*')
  Tok _mul() => Tok('mul', match);

  @ScanRule.string('/')
  Tok _div() => Tok('div', match);

  @ScanRule.string('(')
  Tok _lparen() => Tok('lparen', match);

  @ScanRule.string(')')
  Tok _rparen() => Tok('rparen', match);

  @ScanRule.string('{')
  Tok _lbrace() => Tok('lbrace', match);

  @ScanRule.string('}')
  Tok _rbrace() => Tok('rbrace', match);

  @ScanRule.string(';')
  Tok _semi() => Tok('semi', match);

  @ScanRule.string(',')
  Tok _comma() => Tok('comma', match);

  @ScanRule.string('.')
  Tok _dot() => Tok('dot', match);

  @ScanRule(r'(?<id>[a-zA-Z_][a-zA-Z0-9_]*)')
  Tok _ident(FileSpan id) => Tok('ident', match, <String, Object?>{'id': id.text});

  @ScanRule(r'[ \t\r\n]+')
  void _ws() {}
''';

Map<String, String> _buildBatchALibFiles() {
  final files = <String, String>{
    'lib/tokens.dart': _sharedTokensDart,
  };
  _addThreeModeScanners(
    files,
    stem: 's01_json',
    baseClass: 'JsonScanner',
    tokenType: 'Tok',
    body: _s01JsonBody,
  );
  _addThreeModeScanners(
    files,
    stem: 's02_markdown',
    baseClass: 'MarkdownScanner',
    tokenType: 'Tok',
    body: _s02MarkdownBody,
  );
  _addThreeModeScanners(
    files,
    stem: 's03_uri',
    baseClass: 'UriScanner',
    tokenType: 'Tok',
    body: _s03UriBody,
  );
  _addThreeModeScanners(
    files,
    stem: 's04_semver',
    baseClass: 'SemverScanner',
    tokenType: 'Tok',
    body: _s04SemverBody,
  );
  _addThreeModeScanners(
    files,
    stem: 's05_calc',
    baseClass: 'CalcScanner',
    tokenType: 'Tok',
    body: _s05CalcBody,
    importSourceSpan: true,
  );
  _addThreeModeScanners(
    files,
    stem: 's06_dart_src',
    baseClass: 'DartSrcScanner',
    tokenType: 'Tok',
    body: _s06DartSrcBody,
    importSourceSpan: true,
  );
  return files;
}

const _batchAEntryMainDart = r'''
import 'dart:convert';

import 'package:re2dart/re2dart.dart';
import 'package:re2dart_e2e_temp/s01_json_code.dart';
import 'package:re2dart_e2e_temp/s01_json_regexp.dart';
import 'package:re2dart_e2e_temp/s01_json_table.dart';
import 'package:re2dart_e2e_temp/s02_markdown_code.dart';
import 'package:re2dart_e2e_temp/s02_markdown_regexp.dart';
import 'package:re2dart_e2e_temp/s02_markdown_table.dart';
import 'package:re2dart_e2e_temp/s03_uri_code.dart';
import 'package:re2dart_e2e_temp/s03_uri_regexp.dart';
import 'package:re2dart_e2e_temp/s03_uri_table.dart';
import 'package:re2dart_e2e_temp/s04_semver_code.dart';
import 'package:re2dart_e2e_temp/s04_semver_regexp.dart';
import 'package:re2dart_e2e_temp/s04_semver_table.dart';
import 'package:re2dart_e2e_temp/s05_calc_code.dart';
import 'package:re2dart_e2e_temp/s05_calc_regexp.dart';
import 'package:re2dart_e2e_temp/s05_calc_table.dart';
import 'package:re2dart_e2e_temp/s06_dart_src_code.dart';
import 'package:re2dart_e2e_temp/s06_dart_src_regexp.dart';
import 'package:re2dart_e2e_temp/s06_dart_src_table.dart';
import 'package:re2dart_e2e_temp/tokens.dart';

Map<String, Object?> _runThree(
  Scanner<Tok> Function(String, {Uri? sourceUrl}) makeCode,
  Scanner<Tok> Function(String, {Uri? sourceUrl}) makeTable,
  Scanner<Tok> Function(String, {Uri? sourceUrl}) makeRegexp,
  String input, {
  Uri? sourceUrl,
}) => <String, Object?>{
  'code': drainPull(makeCode(input, sourceUrl: sourceUrl)),
  'table': drainPull(makeTable(input, sourceUrl: sourceUrl)),
  'regexp': drainPull(makeRegexp(input, sourceUrl: sourceUrl)),
};

void main() {
  const s1Doc =
      '{\n'
      '  "name": "re2dart \\"fast\\"\\n\\t\\\\\\u0041",\n'
      '  "version": 1,\n'
      '  "neg": -42,\n'
      '  "pi": 3.14159,\n'
      '  "sci": -2.5e+3,\n'
      '  "active": true,\n'
      '  "legacy": false,\n'
      '  "empty": "",\n'
      '  "extra": null,\n'
      '  "items": [0, 100, 1e6]\n'
      '}';
  const s1Err = '{\n  "ok": 1,\n  @bad\n}';
  const s1Ov = '{"big": 99999999999999999999999999999}';
  const s1Unc = '{"a": "unterminated\n}';

  const s2Doc =
      '# Title\n'
      '### Sub **bold** and __alt__ with *em* and _it_ and ~~del~~\n'
      '> Quoted `code` and \\*literal\\*  \n'
      '- bullet [Dart](https://dart.dev)\n'
      '1. item ![logo](img.png) <https://pub.dev>\n'
      '---\n'
      '```dart\n'
      'final x = 1;\n'
      '```\n';
  const s2Edge = '###### H6\r\n***\r\n~~~sh\r\necho hi\r\n~~~';
  const s2Err = '# Ok\nBad `unclosed';

  const s3Doc =
      '# endpoints\n'
      'https://alice%20b@api.example.com:8443/v1/items%2F42?sort=asc&q=a%20b#top\n'
      'http://localhost/index.html\n'
      'ftp://files.example.org:21\n'
      'mailto:dev%2Bops@example.org?subject=hi\n'
      'urn:ietf:rfc:3986#section-3\n';
  const s3Err = 'http://ok.example/\n://missing-scheme\n';
  const s3Ov = 'https://host:99999999999999999999999999/x';

  const s4Doc =
      '## v1.0.0 - initial release\n'
      '## 2.1.0-alpha.1 - preview\n'
      '## v2.1.0-0alpha.123-rc+build.42 - mixed pre\n'
      '## 3.14.0-rc.2+exp.sha.5114f85 - candidate\n'
      '## 0.0.0+20130313144700 - zero\n';
  const s4BadList = <String>['01.2.3', '1.2', '1.2.3-01', '1.2.3.4', '1.2.3+'];
  const s4Ov = '1.99999999999999999999999.0';

  final big100 = '9876543210' * 10;
  final s5Doc =
      '# calc script\n'
      'x = (2 ** 10 + 3.5e2) / 4 - 1 // inline\n'
      'ok = x >= 100 != 0 == 1 <= 2 < 3 > 0 * 1\n'
      'huge = ${big100}n\n';
  final s5Boundary = 'max = 9223372036854775807\ninf = 1e99999\nbig = ${big100}n\n';
  const s5Ov = 'a = 1\nb = 9223372036854775808\n';
  const s5Err = 'a = 1\nb = 2 @ 3\n';

  const s6Doc =
      '/* header\n'
      ' * doc */\n'
      'class classify {\n'
      '  final finally = 0xDEADBEEF;\n'
      '  final ratio = 2.5e-1 + 10 - 3 * 4 / 2;\n'
      '  final s1 = \'it\\\'s\';\n'
      '  final s2 = "a\\"b";\n'
      '  final r1 = r\'\\n\';\n'
      '  final r2 = r"\\t";\n'
      '  // logic\n'
      '  returning(iff, switcher) {\n'
      '    if (iff == 1 && switcher != 2 || iff <= 3 && iff >= 0) {\n'
      '      for (i = 0; i < 5; i++) { while (i > 0) { i--; } }\n'
      '    } else {\n'
      '      switch (iff) {}\n'
      '    }\n'
      '    return a.b => 1;\n'
      '  }\n'
      '}\n';
  const s6Err1 = 'class A {\n  final x = 1;\n  final y = @;\n}\n';
  const s6Err2 = 'final s = "unterminated\n;';

  final report = <String, Object?>{
    's01': <String, Object?>{
      'doc': _runThree(JsonScannerCode.new, JsonScannerTable.new, JsonScannerRegexp.new, s1Doc),
      'err': _runThree(JsonScannerCode.new, JsonScannerTable.new, JsonScannerRegexp.new, s1Err),
      'ov': _runThree(JsonScannerCode.new, JsonScannerTable.new, JsonScannerRegexp.new, s1Ov),
      'unc': _runThree(JsonScannerCode.new, JsonScannerTable.new, JsonScannerRegexp.new, s1Unc),
    },
    's02': <String, Object?>{
      'doc': _runThree(MarkdownScannerCode.new, MarkdownScannerTable.new, MarkdownScannerRegexp.new, s2Doc),
      'edge': _runThree(MarkdownScannerCode.new, MarkdownScannerTable.new, MarkdownScannerRegexp.new, s2Edge),
      'err': _runThree(MarkdownScannerCode.new, MarkdownScannerTable.new, MarkdownScannerRegexp.new, s2Err),
    },
    's03': <String, Object?>{
      'doc': _runThree(UriScannerCode.new, UriScannerTable.new, UriScannerRegexp.new, s3Doc),
      'err': _runThree(UriScannerCode.new, UriScannerTable.new, UriScannerRegexp.new, s3Err),
      'ov': _runThree(UriScannerCode.new, UriScannerTable.new, UriScannerRegexp.new, s3Ov),
    },
    's04': <String, Object?>{
      'doc': _runThree(SemverScannerCode.new, SemverScannerTable.new, SemverScannerRegexp.new, s4Doc),
      'bad': <String, Object?>{
        for (final bad in s4BadList)
          bad: _runThree(SemverScannerCode.new, SemverScannerTable.new, SemverScannerRegexp.new, bad),
      },
      'ov': _runThree(SemverScannerCode.new, SemverScannerTable.new, SemverScannerRegexp.new, s4Ov),
    },
    's05': <String, Object?>{
      'doc': _runThree(CalcScannerCode.new, CalcScannerTable.new, CalcScannerRegexp.new, s5Doc),
      'boundary': _runThree(CalcScannerCode.new, CalcScannerTable.new, CalcScannerRegexp.new, s5Boundary),
      'ov': _runThree(CalcScannerCode.new, CalcScannerTable.new, CalcScannerRegexp.new, s5Ov),
      'err': _runThree(CalcScannerCode.new, CalcScannerTable.new, CalcScannerRegexp.new, s5Err),
    },
    's06': <String, Object?>{
      'doc': _runThree(DartSrcScannerCode.new, DartSrcScannerTable.new, DartSrcScannerRegexp.new, s6Doc),
      'err1': _runThree(
        DartSrcScannerCode.new,
        DartSrcScannerTable.new,
        DartSrcScannerRegexp.new,
        s6Err1,
        sourceUrl: Uri.parse('package:demo/sample.dart'),
      ),
      'err2': _runThree(DartSrcScannerCode.new, DartSrcScannerTable.new, DartSrcScannerRegexp.new, s6Err2),
    },
  };

  print('__RE2DART_T4_JSON__${jsonEncode(report)}');
}
''';

// ---------------------------------------------------------------------------
// Batch B Scanner Rule Bodies (Scenarios 7–11)
// ---------------------------------------------------------------------------

const _s07UnicodeBody = r'''
  @ScanRule(r'kelvin', caseSensitive: false)
  Tok _kwKelvin() => Tok('kwKelvin', match);

  @ScanRule(r'fast', caseSensitive: false)
  Tok _kwFast() => Tok('kwFast', match);

  @ScanRule(r'σος', caseSensitive: false)
  Tok _kwGreekSos() => Tok('kwGreekSos', match);

  @ScanRule(r'\p{Script=Han}+')
  Tok _han() => Tok('han', match);

  @ScanRule(r'\p{Script=Hiragana}+')
  Tok _hiragana() => Tok('hiragana', match);

  @ScanRule(r'\p{Script=Greek}+')
  Tok _greek() => Tok('greek', match);

  @ScanRule(r'\p{L}+')
  Tok _letter() => Tok('letter', match);

  @ScanRule(r'[0-9]+')
  Tok _number() => Tok('number', match);

  @ScanRule(r'\p{Emoji}+')
  Tok _emoji() => Tok('emoji', match);

  @ScanRule(r'[.,!?:;]+')
  Tok _punct() => Tok('punct', match);

  @ScanRule(r'\s+')
  void _ws() {}
''';

const _s08LogSinkBody = r'''
  int entryCount = 0;
  int infoCount = 0;
  int warnCount = 0;
  int errorCount = 0;
  int statusSum = 0;
  int status5xxCount = 0;
  double totalLatencyMs = 0.0;
  final List<String> timestamps = <String>[];
  final Map<String, int> kvCounts = <String, int>{};
  final List<Map<String, Object?>> errorSpans = <Map<String, Object?>>[];

  Map<String, Object?> snapshot(Map<String, Object?>? err) => <String, Object?>{
    'entryCount': entryCount,
    'infoCount': infoCount,
    'warnCount': warnCount,
    'errorCount': errorCount,
    'statusSum': statusSum,
    'status5xxCount': status5xxCount,
    'totalLatencyMs': totalLatencyMs,
    'timestamps': timestamps,
    'kvCounts': kvCounts,
    'errorSpans': errorSpans,
    'error': err,
  };

  @ScanRule(r'(?<ts>[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}(?:\.[0-9]{1,6})?Z)')
  void _timestamp(String ts) {
    entryCount++;
    timestamps.add(ts);
  }

  @ScanRule.string('INFO')
  void _info() {
    infoCount++;
  }

  @ScanRule.string('WARN')
  void _warn() {
    warnCount++;
  }

  @ScanRule.string('ERROR')
  void _error() {
    errorCount++;
    errorSpans.add(<String, Object?>{
      'url': match.sourceUrl?.toString(),
      'start': matchStart,
      'end': matchEnd,
      'line': match.start.line,
      'col': match.start.column,
      'text': match.text,
    });
  }

  @ScanRule(r'status=(?<httpStatus>[0-9]+)')
  void _status(int httpStatus) {
    statusSum += httpStatus;
    if (httpStatus >= 500) status5xxCount++;
  }

  @ScanRule(r'latency=(?<ms>[0-9]+(?:\.[0-9]+)?)ms')
  void _latency(double ms) {
    totalLatencyMs += ms;
  }

  @ScanRule(r'(?<key>[a-z][a-z0-9_.-]*)=(?<val>[a-zA-Z0-9_./:-]+)')
  void _kv(String key, String val) {
    kvCounts[key] = (kvCounts[key] ?? 0) + 1;
  }

  @ScanRule(r'[ \t\r\n]+')
  void _ws() {}
''';

const _s09YamlBody = r'''
  @ScanRule(r'^(?<spaces> +)', multiLine: true)
  Tok _indent(String spaces) => Tok('indent', match, <String, Object?>{'spaces': spaces});

  @ScanRule(r'(?<key>[a-zA-Z_][a-zA-Z0-9_-]*)(?=:)')
  Tok _key(String key) => Tok('key', match, <String, Object?>{'key': key});

  @ScanRule.string(':')
  Tok _colon() => Tok('colon', match);

  @ScanRule(r'-(?=[ \t])')
  Tok _seqDash() => Tok('seqDash', match);

  @ScanRule(r'"(?<val>(?:[^"\\\r\n]|\\["\\ntr])*)"')
  Tok _doubleQuoted(String val) => Tok('doubleQuoted', match, <String, Object?>{'val': val});

  @ScanRule(r"'(?<val>(?:[^'\r\n]|'')*)'")
  Tok _singleQuoted(String val) => Tok('singleQuoted', match, <String, Object?>{'val': val});

  @ScanRule(r'(?<val>-?(?:0|[1-9][0-9]*)(?:\.[0-9]+(?:[eE][+-]?[0-9]+)?|[eE][+-]?[0-9]+))')
  Tok _float(double val) => Tok('float', match, <String, Object?>{'val': encodeJsonDouble(val)});

  @ScanRule(r'(?<val>-?(?:0|[1-9][0-9]*))')
  Tok _int(int val) => Tok('int', match, <String, Object?>{'val': val});

  @ScanRule.string('true')
  Tok _boolTrue() => Tok('boolTrue', match);

  @ScanRule.string('false')
  Tok _boolFalse() => Tok('boolFalse', match);

  @ScanRule.string('null')
  Tok _nullVal() => Tok('nullVal', match);

  @ScanRule(r'(?<val>[a-zA-Z_/][a-zA-Z0-9_./-]*)')
  Tok _plainScalar(String val) => Tok('plainScalar', match, <String, Object?>{'val': val});

  @ScanRule(r'#[^\r\n]*')
  void _comment() {}

  @ScanRule(r'\r?\n')
  Tok _newline() => Tok('newline', match);

  @ScanRule(r'[ \t]+')
  void _inlineWs() {}
''';

const _s10HtmlBody = r'''
  @ScanRule(r'<!--(?<body>(?:[^-]|-[^-]|--+[^->])*)--+>', dotAll: true)
  Tok _comment(String body) => Tok('comment', match, <String, Object?>{'body': body});

  @ScanRule(r'<!\[CDATA\[(?<cdata>(?:[^\]]|\][^\]]|\]\]+[^\]>])*)\]\]+>', dotAll: true)
  Tok _cdata(String cdata) => Tok('cdata', match, <String, Object?>{'cdata': cdata});

  @ScanRule(r'</(?<tag>[a-zA-Z][a-zA-Z0-9:-]*)>')
  Tok _closeTag(String tag) => Tok('closeTag', match, <String, Object?>{'tag': tag});

  @ScanRule(r'<(?<tag>[a-zA-Z][a-zA-Z0-9:-]*)')
  Tok _openTag(String tag) => Tok('openTag', match, <String, Object?>{'tag': tag});

  @ScanRule.string('/>')
  Tok _selfClose() => Tok('selfClose', match);

  @ScanRule.string('>')
  Tok _tagEnd() => Tok('tagEnd', match);

  @ScanRule(r'(?<name>[a-zA-Z_:][a-zA-Z0-9_.:-]*)="(?<value>[^"]*)"')
  Tok _attrDouble(String name, String value) =>
      Tok('attrDouble', match, <String, Object?>{'name': name, 'value': value});

  @ScanRule(r"(?<name>[a-zA-Z_:][a-zA-Z0-9_.:-]*)='(?<value>[^']*)'")
  Tok _attrSingle(String name, String value) =>
      Tok('attrSingle', match, <String, Object?>{'name': name, 'value': value});

  @ScanRule(r'&(?<entity>[a-zA-Z][a-zA-Z0-9]+);')
  Tok _namedEntity(String entity) => Tok('namedEntity', match, <String, Object?>{'entity': entity});

  @ScanRule(r'&#(?<codePoint>[0-9]+);')
  Tok _decEntity(int codePoint) => Tok('decEntity', match, <String, Object?>{'codePoint': codePoint});

  @ScanRule(r'&#[xX](?<hex>[0-9a-fA-F]+);')
  Tok _hexEntity(String hex) => Tok('hexEntity', match, <String, Object?>{'hex': hex});

  @ScanRule(r"""(?<text>[^<>&"'\s=/]+)""")
  Tok _text(String text) => Tok('text', match, <String, Object?>{'text': text});

  @ScanRule(r'[ \t\r\n]+')
  void _ws() {}
''';

const _s11SqlBody = r'''
  @ScanRule.string('SELECT', caseSensitive: false)
  Tok _kwSelect() => Tok('kwSelect', match);

  @ScanRule.string('FROM', caseSensitive: false)
  Tok _kwFrom() => Tok('kwFrom', match);

  @ScanRule.string('WHERE', caseSensitive: false)
  Tok _kwWhere() => Tok('kwWhere', match);

  @ScanRule.string('JOIN', caseSensitive: false)
  Tok _kwJoin() => Tok('kwJoin', match);

  @ScanRule.string('ON', caseSensitive: false)
  Tok _kwOn() => Tok('kwOn', match);

  @ScanRule.string('ORDER', caseSensitive: false)
  Tok _kwOrder() => Tok('kwOrder', match);

  @ScanRule.string('BY', caseSensitive: false)
  Tok _kwBy() => Tok('kwBy', match);

  @ScanRule.string('AND', caseSensitive: false)
  Tok _kwAnd() => Tok('kwAnd', match);

  @ScanRule.string('OR', caseSensitive: false)
  Tok _kwOr() => Tok('kwOr', match);

  @ScanRule(r'--[^\r\n]*')
  void _lineComment() {}

  @ScanRule(r'/\*(?:[^*]|\*+[^*/])*\*+/')
  void _blockComment() {}

  @ScanRule(r'"(?<name>(?:[^"\r\n]|"")+)"')
  Tok _quotedIdent(String name) => Tok('quotedIdent', match, <String, Object?>{'name': name});

  @ScanRule(r"'(?<val>(?:[^']|'')*)'")
  Tok _stringLit(String val) => Tok('stringLit', match, <String, Object?>{'val': val});

  @ScanRule(r'(?<val>[0-9]+(?:\.[0-9]+(?:[eE][+-]?[0-9]+)?|[eE][+-]?[0-9]+))')
  Tok _float(double val) => Tok('float', match, <String, Object?>{'val': encodeJsonDouble(val)});

  @ScanRule(r'(?<val>[0-9]+)')
  Tok _int(int val) => Tok('int', match, <String, Object?>{'val': val});

  @ScanRule.string('<>')
  Tok _neAngle() => Tok('neAngle', match);

  @ScanRule.string('!=')
  Tok _neBang() => Tok('neBang', match);

  @ScanRule.string('<=')
  Tok _le() => Tok('le', match);

  @ScanRule.string('>=')
  Tok _ge() => Tok('ge', match);

  @ScanRule.string('=')
  Tok _eq() => Tok('eq', match);

  @ScanRule.string('<')
  Tok _lt() => Tok('lt', match);

  @ScanRule.string('>')
  Tok _gt() => Tok('gt', match);

  @ScanRule.string(',')
  Tok _comma() => Tok('comma', match);

  @ScanRule.string('.')
  Tok _dot() => Tok('dot', match);

  @ScanRule.string('(')
  Tok _lparen() => Tok('lparen', match);

  @ScanRule.string(')')
  Tok _rparen() => Tok('rparen', match);

  @ScanRule.string(';')
  Tok _semi() => Tok('semi', match);

  @ScanRule(r'(?<name>[a-zA-Z_][a-zA-Z0-9_]*)')
  Tok _ident(FileSpan name) => Tok('ident', match, <String, Object?>{'name': name.text});

  @ScanRule(r'[ \t\r\n]+')
  void _ws() {}
''';

Map<String, String> _buildBatchBLibFiles() {
  final files = <String, String>{
    'lib/tokens.dart': _sharedTokensDart,
  };
  _addThreeModeScanners(
    files,
    stem: 's07_unicode',
    baseClass: 'UnicodeScanner',
    tokenType: 'Tok',
    body: _s07UnicodeBody,
  );
  _addThreeModeScanners(
    files,
    stem: 's08_log_sink',
    baseClass: 'LogAnalyzerScanner',
    tokenType: 'void',
    body: _s08LogSinkBody,
    extraImports: '',
  );
  _addThreeModeScanners(
    files,
    stem: 's09_yaml',
    baseClass: 'YamlScanner',
    tokenType: 'Tok',
    body: _s09YamlBody,
  );
  _addThreeModeScanners(
    files,
    stem: 's10_html',
    baseClass: 'HtmlScanner',
    tokenType: 'Tok',
    body: _s10HtmlBody,
  );
  _addThreeModeScanners(
    files,
    stem: 's11_sql',
    baseClass: 'SqlScanner',
    tokenType: 'Tok',
    body: _s11SqlBody,
    importSourceSpan: true,
  );
  return files;
}

const _batchBEntryMainDart = r'''
import 'dart:convert';

import 'package:re2dart/re2dart.dart';
import 'package:re2dart_e2e_temp/s07_unicode_code.dart';
import 'package:re2dart_e2e_temp/s07_unicode_regexp.dart';
import 'package:re2dart_e2e_temp/s07_unicode_table.dart';
import 'package:re2dart_e2e_temp/s08_log_sink_code.dart';
import 'package:re2dart_e2e_temp/s08_log_sink_regexp.dart';
import 'package:re2dart_e2e_temp/s08_log_sink_table.dart';
import 'package:re2dart_e2e_temp/s09_yaml_code.dart';
import 'package:re2dart_e2e_temp/s09_yaml_regexp.dart';
import 'package:re2dart_e2e_temp/s09_yaml_table.dart';
import 'package:re2dart_e2e_temp/s10_html_code.dart';
import 'package:re2dart_e2e_temp/s10_html_regexp.dart';
import 'package:re2dart_e2e_temp/s10_html_table.dart';
import 'package:re2dart_e2e_temp/s11_sql_code.dart';
import 'package:re2dart_e2e_temp/s11_sql_regexp.dart';
import 'package:re2dart_e2e_temp/s11_sql_table.dart';
import 'package:re2dart_e2e_temp/tokens.dart';
import 'package:source_span/source_span.dart';

Map<String, Object?> _runThree(
  Scanner<Tok> Function(String, {Uri? sourceUrl}) makeCode,
  Scanner<Tok> Function(String, {Uri? sourceUrl}) makeTable,
  Scanner<Tok> Function(String, {Uri? sourceUrl}) makeRegexp,
  String input, {
  Uri? sourceUrl,
}) => <String, Object?>{
  'code': drainPull(makeCode(input, sourceUrl: sourceUrl)),
  'table': drainPull(makeTable(input, sourceUrl: sourceUrl)),
  'regexp': drainPull(makeRegexp(input, sourceUrl: sourceUrl)),
};

Map<String, Object?> _runLogCode(String input, {Uri? sourceUrl}) {
  final s = LogAnalyzerScannerCode(input, sourceUrl: sourceUrl);
  Map<String, Object?>? err;
  try {
    s.scan();
  } on SourceSpanFormatException catch (e) {
    err = serializeSpanError(e);
  }
  return s.snapshot(err);
}

Map<String, Object?> _runLogTable(String input, {Uri? sourceUrl}) {
  final s = LogAnalyzerScannerTable(input, sourceUrl: sourceUrl);
  Map<String, Object?>? err;
  try {
    s.scan();
  } on SourceSpanFormatException catch (e) {
    err = serializeSpanError(e);
  }
  return s.snapshot(err);
}

Map<String, Object?> _runLogRegexp(String input, {Uri? sourceUrl}) {
  final s = LogAnalyzerScannerRegexp(input, sourceUrl: sourceUrl);
  Map<String, Object?>? err;
  try {
    s.scan();
  } on SourceSpanFormatException catch (e) {
    err = serializeSpanError(e);
  }
  return s.snapshot(err);
}

Map<String, Object?> _runThreeLog(String input, {Uri? sourceUrl}) => <String, Object?>{
  'code': _runLogCode(input, sourceUrl: sourceUrl),
  'table': _runLogTable(input, sourceUrl: sourceUrl),
  'regexp': _runLogRegexp(input, sourceUrl: sourceUrl),
};

void main() {
  const s7Doc = '漢字\u{20000} ひらがな Ελληνικά ΣΟΣ ςος \u212Aelvin fa\u017Ft \u212Aelvins Hello café 42 😀🚀🔥!\u3000ok.';
  const s7LoneLead = 'Hello \uD83D world';
  const s7LoneTrail = 'Hi \uDE00 ok';
  const s7Reversed = '\uDE00\uD83D';
  const s7AstralThenLone = '😀\uD83D';

  const s8Doc =
      '2026-11-17T00:01:02Z INFO method=GET path=/health status=200 latency=1.25ms\n'
      '2026-11-17T00:01:03.500Z WARN method=POST path=/orders status=429 latency=45.5ms region=us-east\n'
      '2026-11-17T00:01:04.125Z ERROR method=POST path=/pay status=503 latency=250.75ms err=upstream_timeout\n'
      '2026-11-17T00:01:05Z ERROR method=GET path=/pay status=500 latency=12.5ms err=db_down\n';
  const s8Err = '2026-11-17T00:01:02Z INFO status=200 latency=1.5ms\n2026-11-17T00:01:03Z @CORRUPT\n';
  const s8Ov = '2026-11-17T00:01:02Z ERROR status=9999999999999999999999999\n';

  const s9Doc =
      '# config\n'
      'service: api-gateway\n'
      'server:\n'
      '  host: "0.0.0.0"\n'
      '  port: 8080\n'
      '  ratio: 0.75\n'
      '  tls: true\n'
      '  debug: false\n'
      '  proxy: null\n'
      '  note: \'it\'\'s ready\'\n'
      '  tags:\n'
      '    - edge-v2\n'
      '    - true_value\n';
  const s9Edge = 'a-b_1: -42\nmy-key: no-colon-here\n';
  const s9Err = 'app: demo\nbad: @oops\n';

  const s10Doc =
      '<!-- multi-line\n'
      '  comment - with -- dashes -->\n'
      '<div id="main" data-role=\'nav\'>\n'
      '  <img src="a.png" alt="" />\n'
      '  <p>Hello &amp; &lt;world&gt; &quot; &#123; &#x1F600;</p>\n'
      '  <![CDATA[raw\n'
      '  <text> & stuff]]>\n'
      '  <!-- second\n'
      '  comment -->\n'
      '</div>\n';
  const s10Err1 = '<p>a & b</p>';
  const s10Err2 = '<p>ok</p>\n<!-- unclosed';

  const s11Doc =
      '-- user query\n'
      'select u.order_id, u."User Name", selection, android, byte, format\n'
      'From users u\n'
      '/* join\n'
      '   orders */\n'
      'Join orders o On u.id = o.user_id\n'
      'Where (o.total >= 99.50 aNd o.qty <> 0 oR o.score != 1)\n'
      '  AND o.rank <= 10 AND o.age > 18 AND o.age < 65\n'
      '  AND u.last_name = \'O\'\'Brien\'\n'
      'order BY u.order_id;\n';
  const s11Edge = 'Select a FROM b; SELECT c from d;';
  const s11Err = 'SELECT id\nFROM users\nWHERE name = \'unclosed';

  final report = <String, Object?>{
    's07': <String, Object?>{
      'doc': _runThree(UnicodeScannerCode.new, UnicodeScannerTable.new, UnicodeScannerRegexp.new, s7Doc),
      'loneLead': _runThree(UnicodeScannerCode.new, UnicodeScannerTable.new, UnicodeScannerRegexp.new, s7LoneLead),
      'loneTrail': _runThree(UnicodeScannerCode.new, UnicodeScannerTable.new, UnicodeScannerRegexp.new, s7LoneTrail),
      'reversed': _runThree(UnicodeScannerCode.new, UnicodeScannerTable.new, UnicodeScannerRegexp.new, s7Reversed),
      'astralThenLone': _runThree(UnicodeScannerCode.new, UnicodeScannerTable.new, UnicodeScannerRegexp.new, s7AstralThenLone),
    },
    's08': <String, Object?>{
      'doc': _runThreeLog(s8Doc, sourceUrl: Uri.parse('file:///var/log/api.log')),
      'err': _runThreeLog(s8Err, sourceUrl: Uri.parse('file:///var/log/bad.log')),
      'ov': _runThreeLog(s8Ov, sourceUrl: Uri.parse('file:///var/log/ov.log')),
    },
    's09': <String, Object?>{
      'doc': _runThree(YamlScannerCode.new, YamlScannerTable.new, YamlScannerRegexp.new, s9Doc),
      'edge': _runThree(YamlScannerCode.new, YamlScannerTable.new, YamlScannerRegexp.new, s9Edge),
      'err': _runThree(YamlScannerCode.new, YamlScannerTable.new, YamlScannerRegexp.new, s9Err),
    },
    's10': <String, Object?>{
      'doc': _runThree(HtmlScannerCode.new, HtmlScannerTable.new, HtmlScannerRegexp.new, s10Doc),
      'err1': _runThree(HtmlScannerCode.new, HtmlScannerTable.new, HtmlScannerRegexp.new, s10Err1),
      'err2': _runThree(HtmlScannerCode.new, HtmlScannerTable.new, HtmlScannerRegexp.new, s10Err2),
    },
    's11': <String, Object?>{
      'doc': _runThree(SqlScannerCode.new, SqlScannerTable.new, SqlScannerRegexp.new, s11Doc),
      'edge': _runThree(SqlScannerCode.new, SqlScannerTable.new, SqlScannerRegexp.new, s11Edge),
      'err': _runThree(SqlScannerCode.new, SqlScannerTable.new, SqlScannerRegexp.new, s11Err),
    },
  };

  print('__RE2DART_T4_JSON__${jsonEncode(report)}');
}
''';

// ---------------------------------------------------------------------------
// Scenario 12: OrderScanner + build.yaml + CLI Entrypoint
// ---------------------------------------------------------------------------

const _s12Doc =
    '# batch\n'
    'order id: 123456789012345678901234567890n BUY AAPL 25 @ 189.50\n'
    'ORDER id: 99n sell order_book 10 @ 42.25\n';

String _s12BuildYaml(String mode) =>
    '''
targets:
  \$default:
    builders:
      re2dart:
        options:
          mode: $mode
''';

String _orderScannerSource({required String annotationMode}) => _scannerFile(
  partFileName: 'order_scanner.g.dart',
  className: 'OrderScanner',
  modeExpr: annotationMode,
  tokenType: 'Tok',
  importSourceSpan: true,
  body: r'''
  @ScanRule.string('ORDER', caseSensitive: false)
  Tok _kwOrder() => Tok('kwOrder', match);

  @ScanRule.string('BUY', caseSensitive: false)
  Tok _kwBuy() => Tok('kwBuy', match);

  @ScanRule.string('SELL', caseSensitive: false)
  Tok _kwSell() => Tok('kwSell', match);

  @ScanRule(r'(?<label>[a-zA-Z_][a-zA-Z0-9_]*)(?=:)')
  Tok _label(String label) => Tok('label', match, <String, Object?>{'label': label});

  @ScanRule.string(':')
  Tok _colon() => Tok('colon', match);

  @ScanRule.string('@')
  Tok _at() => Tok('at', match);

  @ScanRule(r'(?<id>[0-9]+)n')
  Tok _bigId(BigInt id) => Tok('bigId', match, <String, Object?>{'id': id.toString()});

  @ScanRule(r'(?<price>[0-9]+\.[0-9]+)')
  Tok _price(double price) => Tok('price', match, <String, Object?>{'price': encodeJsonDouble(price)});

  @ScanRule(r'(?<qty>[0-9]+)')
  Tok _qty(int qty) => Tok('qty', match, <String, Object?>{'qty': qty});

  @ScanRule(r'(?<sym>[a-zA-Z_][a-zA-Z0-9_]*)')
  Tok _sym(FileSpan sym) => Tok('sym', match, <String, Object?>{'sym': sym.text});

  @ScanRule(r'[ \t\r\n]+|#[^\r\n]*')
  void _ws() {}
''',
);

const _s12EntryMainDart = r'''
import 'dart:convert';

import 'package:re2dart_e2e_temp/order_scanner.dart';
import 'package:re2dart_e2e_temp/tokens.dart';

void main() {
  const s12Doc =
      '# batch\n'
      'order id: 123456789012345678901234567890n BUY AAPL 25 @ 189.50\n'
      'ORDER id: 99n sell order_book 10 @ 42.25\n';
  const s12Ov = 'ORDER BUY AAPL 9999999999999999999999999 @ 1.50';
  const s12Err = 'ORDER BUY AAPL 10 @ 1.50\n\$bad\n';

  final report = <String, Object?>{
    'doc': drainPull(OrderScanner(s12Doc)),
    'ov': drainPull(OrderScanner(s12Ov)),
    'err': drainPull(OrderScanner(s12Err)),
  };

  print('__RE2DART_T4_JSON__${jsonEncode(report)}');
}
''';
