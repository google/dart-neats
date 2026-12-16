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

import 'src/annotations.dart';
import 'src/dfa/charset.dart';
import 'src/dfa/determinize.dart';
import 'src/dfa/fallback.dart';
import 'src/dfa/ir.dart';
import 'src/dfa/minimize.dart';
import 'src/dfa/regalloc.dart' as regalloc;
import 'src/dfa/tnfa.dart';
import 'src/emit/emit_dart_code.dart';
import 'src/emit/emit_dart_regexp.dart';
import 'src/emit/emit_dart_table.dart';
import 'src/emit/emit_dot.dart';
import 'src/emit/emit_json.dart';
import 'src/emit/emit_mermaid.dart';
import 'src/syntax/ast.dart';
import 'src/syntax/parser.dart';

export 'src/annotations.dart'
    show CodeStrategy, MatchPolicy, ScannerMode, TableCompression, TableLayout;
export 'src/dfa/charset.dart' show ScannerCompileException;
export 'src/dfa/ir.dart'
    show
        CaptureDartType,
        CaptureParamBinding,
        ConstructorParamBinding,
        ConstructorParamKind,
        IrAlphabet,
        IrAlphabetRange,
        IrCapture,
        IrMatch,
        IrRule,
        IrStartStates,
        IrState,
        IrTagOp,
        IrTagOpKind,
        IrTransition,
        RuleActionBinding,
        RuleReturnKind,
        ScannerBindingSpec,
        ScannerIr,
        interpretScannerIr;
export 'src/dfa/subset_check.dart'
    show CaptureTargetType, SubsetCheckResult, checkCaptureSubset;
export 'src/emit/emit_dart_code.dart' show emitDartCode;
export 'src/emit/emit_dart_table.dart' show buildScannerTable, emitDartTable;
export 'src/emit/emit_dot.dart' show emitDot;
export 'src/emit/emit_json.dart' show emitJson;
export 'src/emit/emit_mermaid.dart' show emitMermaid;
export 'src/syntax/ast.dart'
    show
        AlternationNode,
        AssertionKind,
        AssertionNode,
        CaptureNode,
        CharClassItem,
        CharClassLiteral,
        CharClassNode,
        CharClassRange,
        CharClassShorthand,
        CharClassUnicodeProperty,
        CodePointRange,
        DotNode,
        EmptyNode,
        LiteralNode,
        LookaheadNode,
        QuantifierNode,
        RegexNode,
        SequenceNode,
        ShorthandClass,
        complementRanges,
        intersectRanges,
        maxBmpCodeUnit,
        maxUnicodeCodePoint,
        normalizeRanges,
        rangesContain,
        subtractRanges,
        unionRanges;
export 'src/syntax/parser.dart' show parseRegex, parseStringLiteral;

/// Pattern specification for a single scanner rule in [RuleSpec].
@immutable
sealed class RulePattern {
  const RulePattern._();

  /// Creates a regular-expression rule pattern parsed by [parseRegex].
  const factory RulePattern.regexp(
    String pattern, {
    bool caseSensitive,
    bool multiLine,
    bool dotAll,
  }) = RegexpRulePattern;

  /// Creates an exact literal string rule pattern lowered by
  /// [parseStringLiteral] without regular-expression escaping.
  const factory RulePattern.string(
    String value, {
    bool caseSensitive,
  }) = StringRulePattern;

  /// Whether matching is case-sensitive.
  bool get caseSensitive;
}

/// Regular-expression rule pattern for [RuleSpec].
@immutable
final class RegexpRulePattern extends RulePattern {
  /// Creates a regular-expression rule pattern.
  const RegexpRulePattern(
    this.pattern, {
    this.caseSensitive = true,
    this.multiLine = false,
    this.dotAll = false,
  }) : super._();

  /// Dart [RegExp] regular-subset pattern source.
  final String pattern;

  @override
  final bool caseSensitive;

  /// Whether `^` and `$` match at line terminators (ECMA-262 `/m`).
  final bool multiLine;

  /// Whether `.` matches line terminators (ECMA-262 `/s`).
  final bool dotAll;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is RegexpRulePattern &&
          pattern == other.pattern &&
          caseSensitive == other.caseSensitive &&
          multiLine == other.multiLine &&
          dotAll == other.dotAll;

  @override
  int get hashCode =>
      Object.hash(RegexpRulePattern, pattern, caseSensitive, multiLine, dotAll);

  @override
  String toString() =>
      'RegexpRulePattern(pattern: $pattern, caseSensitive: $caseSensitive, '
      'multiLine: $multiLine, dotAll: $dotAll)';
}

/// Exact unescaped string-literal rule pattern for [RuleSpec].
@immutable
final class StringRulePattern extends RulePattern {
  /// Creates a string-literal rule pattern.
  const StringRulePattern(
    this.value, {
    this.caseSensitive = true,
  }) : super._();

  /// Exact literal string to match.
  final String value;

  @override
  final bool caseSensitive;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is StringRulePattern &&
          value == other.value &&
          caseSensitive == other.caseSensitive;

  @override
  int get hashCode => Object.hash(StringRulePattern, value, caseSensitive);

  @override
  String toString() =>
      'StringRulePattern(value: $value, caseSensitive: $caseSensitive)';
}

/// Named rule definition passed to [compileScanner].
@immutable
final class RuleSpec {
  /// Creates a named scanner rule specification.
  const RuleSpec(this.name, this.pattern);

  /// Rule identifier stored in [IrRule.name] and diagnostics.
  final String name;

  /// Pattern matched by this rule.
  final RulePattern pattern;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is RuleSpec && name == other.name && pattern == other.pattern;

  @override
  int get hashCode => Object.hash(RuleSpec, name, pattern);

  @override
  String toString() => 'RuleSpec(name: $name, pattern: $pattern)';
}

/// Compiled pure-Dart scanner automaton and metadata returned by
/// [compileScanner].
@immutable
final class CompiledScanner {
  const CompiledScanner._({
    required ScannerIr ir,
    required this.rules,
    required this.unicode,
    required this.matchPolicy,
    required this.parsedRules,
    required List<Set<int>> nonNullCaptureGroups,
  }) : _ir = ir,
       _nonNullCaptureGroups = nonNullCaptureGroups;

  final ScannerIr _ir;
  final List<Set<int>> _nonNullCaptureGroups;

  /// Unmodifiable list of input rules in declaration order (`0..rules.length - 1`).
  final List<RuleSpec> rules;

  /// Whether this scanner was compiled in Unicode (`unicode: true`) mode.
  final bool unicode;

  /// Match disambiguation policy used when compiling this scanner.
  final MatchPolicy matchPolicy;

  /// Unmodifiable list of parsed [RegexNode] ASTs aligned 1-to-1 with [rules].
  final List<RegexNode> parsedRules;

  /// Returns the unmodifiable set of 1-based capture group indices guaranteed
  /// non-null on every reachable observable accepting path of [ruleId].
  ///
  /// Throws [RangeError] if [ruleId] is not in `0..rules.length - 1`.
  Set<int> nonNullCaptureGroups(int ruleId) {
    RangeError.checkValidIndex(ruleId, _nonNullCaptureGroups, 'ruleId');
    return _nonNullCaptureGroups[ruleId];
  }

  /// Returns the canonical, deeply immutable [ScannerIr].
  ScannerIr toIr() => _ir;

  /// Serializes [toIr] to canonical `re2dart-ir` v1 JSON.
  String toJson({bool pretty = true}) => emitJson(_ir, pretty: pretty);

  /// Renders [toIr] as a Graphviz DOT `digraph`.
  String toDot({String graphName = 're2dart'}) =>
      emitDot(_ir, graphName: graphName);

  /// Renders [toIr] as a Mermaid `stateDiagram-v2` diagram.
  String toMermaid() => emitMermaid(_ir);

  /// Emits Dart direct control-flow source code (`ScannerMode.code`).
  String toDartCode({
    CodeStrategy strategy = CodeStrategy.loopSwitch,
    ScannerBindingSpec? binding,
    String standaloneClassName = 'GeneratedScanner',
  }) => emitDartCode(
    _ir,
    strategy: strategy,
    binding: binding,
    standaloneClassName: standaloneClassName,
  );

  /// Emits Dart compact 16-bit table-driven source code (`ScannerMode.table`).
  String toDartTable({
    TableLayout layout = TableLayout.auto,
    ScannerBindingSpec? binding,
    String standaloneClassName = 'GeneratedScanner',
  }) => emitDartTable(
    _ir,
    layout: layout,
    binding: binding,
    standaloneClassName: standaloneClassName,
  );

  /// Emits Dart conflict-graph-partitioned `RegExp` source code
  /// (`ScannerMode.regexp`).
  String toDartRegExp({
    ScannerBindingSpec? binding,
    String standaloneClassName = 'GeneratedScanner',
  }) => emitDartRegExpFromRules(
    rules: <RegExpRuleInput>[
      for (var i = 0; i < rules.length; i++)
        _toRegExpRuleInput(i, rules[i], parsedRules[i], _ir.rules[i]),
    ],
    unicode: unicode,
    matchPolicy: matchPolicy,
    binding: binding,
    standaloneClassName: standaloneClassName,
    midSurrogateMatch: unicode && binding == null
        ? interpretScannerIr(
            _ir,
            '\uD83D\uDE00',
            1,
            stickySurrogateStepBack: false,
          )
        : null,
    hasPrecomputedMidSurrogate: true,
  );
}

/// Emits Dart conflict-graph-partitioned `RegExp` source code for [compiled]
/// (`ScannerMode.regexp`).
String emitDartRegExp(
  CompiledScanner compiled, {
  ScannerBindingSpec? binding,
  String standaloneClassName = 'GeneratedScanner',
}) => compiled.toDartRegExp(
  binding: binding,
  standaloneClassName: standaloneClassName,
);

RegExpRuleInput _toRegExpRuleInput(
  int id,
  RuleSpec spec,
  RegexNode ast,
  IrRule irRule,
) => switch (spec.pattern) {
  RegexpRulePattern(:final caseSensitive, :final multiLine, :final dotAll) =>
    RegExpRuleInput(
      id: id,
      name: spec.name,
      ast: ast,
      caseSensitive: caseSensitive,
      multiLine: multiLine,
      dotAll: dotAll,
      captureCount: irRule.captures.length,
    ),
  StringRulePattern(:final caseSensitive) => RegExpRuleInput(
    id: id,
    name: spec.name,
    ast: ast,
    caseSensitive: caseSensitive,
    multiLine: false,
    dotAll: false,
    captureCount: irRule.captures.length,
  ),
};

/// Compiles [rules] through the full pure-Dart 10-stage LA-TDFA compiler
/// pipeline into a [CompiledScanner].
///
/// Throws `SourceSpanFormatException` directly from [parseRegex] if any
/// [RegexpRulePattern] contains a syntax error or unsupported construct, with
/// exact UTF-16 offsets pointing into that pattern.
///
/// Throws [ScannerCompileException] if [rules] is empty, any size/repeat bound
/// is invalid (`maxRepeat < 0`, `maxTnfaStates <= 0`, `maxTdfaStates <= 0`), a
/// state budget is exceeded, a rule is shadowed (when [checkShadowing] is
/// `true`), or a rule can match the empty string (when [allowEmptyMatch] is
/// `false`).
CompiledScanner compileScanner(
  List<RuleSpec> rules, {
  bool unicode = true,
  MatchPolicy matchPolicy = MatchPolicy.longestMatch,
  int maxRepeat = 1000,
  int maxTnfaStates = 100000,
  int maxTdfaStates = 50000,
  bool allowEmptyMatch = false,
  bool checkShadowing = true,
  bool minimize = true,
  bool allocateRegisters = true,
}) {
  if (rules.isEmpty) {
    throw const ScannerCompileException(
      'Scanner must define at least one rule',
    );
  }
  if (maxRepeat < 0) {
    throw ScannerCompileException(
      'maxRepeat must be non-negative, got $maxRepeat',
    );
  }
  if (maxTnfaStates <= 0) {
    throw ScannerCompileException(
      'maxTnfaStates must be positive, got $maxTnfaStates',
    );
  }
  if (maxTdfaStates <= 0) {
    throw ScannerCompileException(
      'maxTdfaStates must be positive, got $maxTdfaStates',
    );
  }

  final ruleList = List<RuleSpec>.unmodifiable(rules);
  final parsed = <RegexNode>[];
  final loweredRules = <LoweredRule>[];

  // Stages 1-3: Parse, case-fold, and lower each rule to UTF-16 code units.
  for (var i = 0; i < ruleList.length; i++) {
    final rule = ruleList[i];
    final (ast, caseSensitive, dotAll) = switch (rule.pattern) {
      RegexpRulePattern(
        pattern: final source,
        :final caseSensitive,
        :final multiLine,
        :final dotAll,
      ) =>
        (
          parseRegex(
            source,
            unicode: unicode,
            caseSensitive: caseSensitive,
            multiLine: multiLine,
            dotAll: dotAll,
            maxRepeat: maxRepeat,
          ),
          caseSensitive,
          dotAll,
        ),
      StringRulePattern(:final value, :final caseSensitive) => (
        parseStringLiteral(value, unicode: unicode),
        caseSensitive,
        false,
      ),
    };

    final LoweredNode lowered;
    try {
      lowered = lowerRegexToUtf16(
        ast,
        unicode: unicode,
        caseSensitive: caseSensitive,
        dotAll: dotAll,
      );
    } on ScannerCompileException catch (e) {
      if (e.ruleName != null) rethrow;
      throw ScannerCompileException(
        e.message,
        span: e.span,
        ruleName: rule.name,
        counterexample: e.counterexample,
      );
    }

    parsed.add(ast);
    loweredRules.add(LoweredRule(id: i, name: rule.name, root: lowered));
  }

  // Stage 4: UTF-16 equivalence-class partitioning.
  final alphabet = partitionAlphabet(
    <LoweredNode>[for (final r in loweredRules) r.root],
    unicode: unicode,
  );

  // Stage 5: Dual-exit Thompson Tagged NFA construction.
  final tnfa = buildScannerTnfa(
    loweredRules,
    alphabet,
    maxTnfaStates: maxTnfaStates,
  );

  // Stage 6: Lookahead Tagged DFA determinization.
  var tdfa = determinizeTnfa(
    tnfa,
    unicode: unicode,
    matchPolicy: matchPolicy,
    maxTdfaStates: maxTdfaStates,
  );

  // Stage 7: 3-site fallback, shadowing, empty-match, and capture-nullability
  // analysis.
  final fallbackResult = analyzeFallbacksAndDiagnostics(
    tdfa,
    allowEmptyMatch: allowEmptyMatch,
    checkShadowing: checkShadowing,
  );
  tdfa = fallbackResult.tdfa;

  // Stage 8: Valmari-Lehtinen TDFA minimization.
  if (minimize) {
    tdfa = minimizeTdfa(tdfa);
  }

  // Stage 9: Execution-exact 5-block CFG register allocation (+ optional
  // post-allocation re-minimization).
  if (allocateRegisters) {
    tdfa = regalloc.allocateRegisters(tdfa, minimizeAfter: minimize);
  }

  // Stage 10: Canonical ScannerIr emission and invariant validation.
  final ir = tdfa.toScannerIr()..validate();

  return CompiledScanner._(
    ir: ir,
    rules: ruleList,
    unicode: unicode,
    matchPolicy: matchPolicy,
    parsedRules: List<RegexNode>.unmodifiable(parsed),
    nonNullCaptureGroups: fallbackResult.nonNullCaptureGroups,
  );
}
