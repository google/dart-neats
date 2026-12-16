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
import 'package:source_span/source_span.dart';

part 'calc_scanner.g.dart';

/// Token hierarchy emitted by [CalcScanner].
sealed class Token {
  const Token(this.span);

  /// Lazy source span covering this token.
  final FileSpan span;
}

/// Reserved keyword token (`let`, `return`).
final class KeywordToken extends Token {
  const KeywordToken(this.keyword, super.span);

  final String keyword;

  @override
  String toString() => 'Keyword($keyword)';
}

/// 64-bit integer literal token (decimal or hexadecimal).
final class IntToken extends Token {
  const IntToken(this.value, super.span);

  final int value;

  @override
  String toString() => 'Int($value)';
}

/// IEEE-754 floating-point literal token.
final class FloatToken extends Token {
  const FloatToken(this.value, super.span);

  final double value;

  @override
  String toString() => 'Float($value)';
}

/// Identifier token backed by a zero-copy lazy [FileSpan].
final class IdentToken extends Token {
  const IdentToken(super.span);

  String get name => span.text;

  @override
  String toString() => 'Ident($name)';
}

/// Punctuation or arithmetic operator token.
final class OpToken extends Token {
  const OpToken(this.symbol, super.span);

  final String symbol;

  @override
  String toString() => 'Op($symbol)';
}

/// Pull-based expression and statement lexer compiled to direct Dart DFA code.
@ScannerConfig(mode: ScannerMode.code)
abstract class CalcScanner extends Scanner<Token> {
  factory CalcScanner(String source, {Uri? sourceUrl}) = _$CalcScanner;

  CalcScanner._(super.source, {super.sourceUrl});

  @ScanRule.string('let')
  Token _let() => KeywordToken('let', match);

  @ScanRule.string('return')
  Token _return() => KeywordToken('return', match);

  @ScanRule.string('**')
  Token _power() => OpToken('**', match);

  @ScanRule.string('==')
  Token _equals() => OpToken('==', match);

  @ScanRule(r'(?<num>[0-9]+\.[0-9]+(?:[eE][+-]?[0-9]+)?)')
  Token _float(double num) => FloatToken(num, match);

  @ScanRule(r'(?<hex>0[xX][0-9a-fA-F]+)')
  Token _hex(int hex) => IntToken(hex, match);

  @ScanRule(r'(?<digits>[0-9]+)')
  Token _decimal(int digits) => IntToken(digits, match);

  @ScanRule(r'(?<id>[a-zA-Z_]\w*)')
  Token _identifier(FileSpan id) => IdentToken(id);

  @ScanRule(r'[+\-*/=()]')
  Token _punct() => OpToken(match.text, match);

  @ScanRule(r'\s+|//[^\r\n]*')
  void _trivia() {}
}

void main() {
  const input =
      'let returnValue = 0x2a + 3.5 ** (count - 1) // compute\n'
      'return returnValue == 42';

  final scanner = CalcScanner(input, sourceUrl: Uri.parse('calc.expr'));
  final tokens = <Token>[];
  for (var token = scanner.scan(); token != null; token = scanner.scan()) {
    tokens.add(token);
  }

  final rendered = tokens.map((t) => t.toString()).join(', ');
  print(rendered);

  const expected =
      'Keyword(let), Ident(returnValue), Op(=), Int(42), Op(+), Float(3.5), '
      'Op(**), Op((), Ident(count), Op(-), Int(1), Op()), Keyword(return), '
      'Ident(returnValue), Op(==), Int(42)';
  if (rendered != expected) {
    throw StateError('Unexpected token stream:\n  got: $rendered');
  }

  // Verify default SourceSpan error reporting on unmatched input.
  final badScanner = CalcScanner('1 + @', sourceUrl: Uri.parse('bad.expr'));
  badScanner.scan(); // 1
  badScanner.scan(); // +
  try {
    badScanner.scan();
    throw StateError('Expected SourceSpanFormatException on "@".');
  } on SourceSpanFormatException catch (e) {
    if (e.span?.text != '@' || e.span?.start.offset != 4) {
      throw StateError('Unexpected error span: $e');
    }
  }
}
