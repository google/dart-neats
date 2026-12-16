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
import 'package:meta/meta_meta.dart';

/// Output runtime mode for generated Dart scanner classes.
enum ScannerMode {
  /// Direct executable Dart control flow (fastest on VM JIT/AOT).
  code,

  /// Shared runtime interpreter + compact Base64-encoded 16-bit `Uint16List`
  /// transition tables (small compiled size, strict O(n) linear time).
  table,

  /// Conflict-graph-partitioned `dart:core` [RegExp] bucket(s) (smallest
  /// possible compiled binary size).
  regexp,
}

/// Direct control-flow code generation strategy for [ScannerMode.code].
enum CodeStrategy {
  /// Baseline default: structured `while (true) { switch (state) { ... } }`
  /// with Dart 3 relational switch patterns, `inDegree == 1` tunneling,
  /// hoisted bounds checks, and tag-free Kleene self-loop fast paths.
  loopSwitch,

  /// ASCII-weighted balanced `if (c <= pivot)` binary search trees.
  nestedIfs,

  /// 128-entry ASCII lookup table + `_unicodeEc` classifier + dense `switch`.
  classSwitch,

  /// `@pragma('vm:prefer-inline')` acyclic/entry helpers + local SCC loops.
  stateFunctions,
}

/// Transition-table packing layout for [ScannerMode.table].
enum TableLayout {
  /// Automatically selects [equivalenceStride] when
  /// `(stateCount + 1) * stride <= 16384`, otherwise [rowDisplacement].
  auto,

  /// Power-of-two equivalence-class stride table with pre-shifted state IDs.
  equivalenceStride,

  /// Tarjan-Yao `base`/`check`/`next`/`default` row-displacement compression.
  rowDisplacement,
}

/// Alias for [TableLayout] retained for design-document compatibility.
typedef TableCompression = TableLayout;

/// Automaton match disambiguation policy.
enum MatchPolicy {
  /// Standard lexer semantics: longest effective match wins, ties broken by
  /// rule declaration order, and submatches within the winning rule follow
  /// ECMAScript leftmost-greedy priority.
  longestMatch,

  /// Exact `dart:core` [RegExp.matchAsPrefix] semantics: first matching
  /// alternative wins, and greedy/reluctant quantifiers follow ECMAScript
  /// backtracking priority.
  leftmostFirst,
}

/// Optional class-level configuration annotation for `Scanner` subclasses.
@immutable
@Target({TargetKind.classType})
final class ScannerConfig {
  /// Creates a scanner configuration annotation.
  const ScannerConfig({
    this.mode = ScannerMode.code,
    this.unicode = true,
    this.codeStrategy = CodeStrategy.loopSwitch,
    this.tableLayout = TableLayout.auto,
    this.maxRepeat = 1000,
    this.maxTnfaStates,
    this.maxTdfaStates,
  }) : assert(maxRepeat >= 0, 'maxRepeat must be non-negative'),
       assert(
         maxTnfaStates == null || maxTnfaStates > 0,
         'maxTnfaStates must be positive',
       ),
       assert(
         maxTdfaStates == null || maxTdfaStates > 0,
         'maxTdfaStates must be positive',
       );

  /// Dart runtime backend mode to emit.
  final ScannerMode mode;

  /// Whether patterns use ECMAScript Unicode (`/u`) semantics (default `true`).
  final bool unicode;

  /// Direct control-flow strategy used when [mode] is [ScannerMode.code].
  final CodeStrategy codeStrategy;

  /// Table packing layout used when [mode] is [ScannerMode.table].
  final TableLayout tableLayout;

  /// Maximum bounded quantifier repetition count allowed before compile error.
  final int maxRepeat;

  /// Optional upper bound on Thompson TNFA states before compile error.
  final int? maxTnfaStates;

  /// Optional upper bound on Lookahead TDFA states before compile error.
  final int? maxTdfaStates;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is ScannerConfig &&
          mode == other.mode &&
          unicode == other.unicode &&
          codeStrategy == other.codeStrategy &&
          tableLayout == other.tableLayout &&
          maxRepeat == other.maxRepeat &&
          maxTnfaStates == other.maxTnfaStates &&
          maxTdfaStates == other.maxTdfaStates;

  @override
  int get hashCode => Object.hash(
    mode,
    unicode,
    codeStrategy,
    tableLayout,
    maxRepeat,
    maxTnfaStates,
    maxTdfaStates,
  );

  @override
  String toString() =>
      'ScannerConfig(mode: $mode, unicode: $unicode, '
      'codeStrategy: $codeStrategy, tableLayout: $tableLayout, '
      'maxRepeat: $maxRepeat, maxTnfaStates: $maxTnfaStates, '
      'maxTdfaStates: $maxTdfaStates)';
}

/// Marks an action method on a `Scanner` subclass as a lexical rule.
@immutable
@Target({TargetKind.method})
final class ScanRule {
  /// Matches a pattern in the regular subset of Dart [RegExp] syntax.
  const ScanRule(
    this.pattern, {
    this.caseSensitive = true,
    this.multiLine = false,
    this.dotAll = false,
  }) : isLiteral = false;

  /// Matches an exact unescaped string literal without regex escaping.
  const ScanRule.string(
    this.pattern, {
    this.caseSensitive = true,
  }) : isLiteral = true,
       multiLine = false,
       dotAll = false;

  /// The regex pattern or literal text (when [isLiteral] is `true`).
  final String pattern;

  /// Whether [pattern] is an unescaped literal string (`@ScanRule.string`).
  final bool isLiteral;

  /// Whether matching is case-sensitive (default `true`).
  final bool caseSensitive;

  /// Whether `^` and `$` match line boundaries in addition to input boundaries.
  final bool multiLine;

  /// Whether `.` also matches line terminators (`\n`, `\r`, `\u2028`, `\u2029`).
  final bool dotAll;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is ScanRule &&
          pattern == other.pattern &&
          isLiteral == other.isLiteral &&
          caseSensitive == other.caseSensitive &&
          multiLine == other.multiLine &&
          dotAll == other.dotAll;

  @override
  int get hashCode =>
      Object.hash(pattern, isLiteral, caseSensitive, multiLine, dotAll);

  @override
  String toString() => isLiteral
      ? 'ScanRule.string($pattern, caseSensitive: $caseSensitive)'
      : 'ScanRule($pattern, caseSensitive: $caseSensitive, '
            'multiLine: $multiLine, dotAll: $dotAll)';
}
