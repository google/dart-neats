# re2dart

A pure-Dart ahead-of-time regular expression and lexical scanner compiler,
runtime, and code generator.

**Disclaimer:** This is not an officially supported Google product.

## Defining a Scanner

Extend `Scanner<T>` and annotate rule methods with `@ScanRule` or
`@ScanRule.string`; named capture groups `(?<name>...)` bind directly to
parameters of type `FileSpan`, `SourceSpan`, `String`, `int`, `double`, or
`BigInt`.

```dart
import 'package:re2dart/re2dart.dart';
import 'package:source_span/source_span.dart';

part 'calc_scanner.g.dart';

@ScannerConfig(mode: ScannerMode.code)
abstract class CalcScanner extends Scanner<Token> {
  factory CalcScanner(String source, {Uri? sourceUrl}) = _$CalcScanner;
  CalcScanner._(super.source, {super.sourceUrl});

  @ScanRule.string('return')
  Token _return() => KeywordToken('return', match);

  @ScanRule(r'(?<digits>[0-9]+)')
  Token _int(int digits) => IntToken(digits, match);

  @ScanRule(r'(?<id>[a-zA-Z_]\w*)')
  Token _ident(FileSpan id) => IdentToken(id);

  @ScanRule(r'\s+')
  void _whitespace() {}
}
```

## Code Generation & CLI

Generate `*.g.dart` part files via `build_runner` or directly with the
`re2dart` CLI, or inspect single patterns and rule specs in any output mode.

```sh
dart run build_runner build
dart run re2dart
dart run re2dart --check
dart run re2dart compile example/calc_scanner.dart --mode=dot
```

## Output Modes

 * `code`: Direct Dart DFA control flow (`loopSwitch`, `nestedIfs`,
   `classSwitch`, `stateFunctions`).
 * `table`: Compact Base64-encoded 16-bit `Uint16List` tables driven by a
   shared runtime interpreter.
 * `regexp`: Conflict-partitioned `dart:core` `RegExp` buckets for minimal
   compiled code size.
 * `json`, `dot`, `mermaid`: Portable `re2dart-ir` v1 JSON, Graphviz `digraph`,
   and Mermaid `stateDiagram-v2` outputs.
