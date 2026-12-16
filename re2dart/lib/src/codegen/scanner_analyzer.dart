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

import 'dart:convert';

import 'package:analyzer/dart/analysis/results.dart';
import 'package:analyzer/dart/ast/ast.dart';
import 'package:analyzer/dart/constant/value.dart';
import 'package:analyzer/dart/element/element.dart';
import 'package:analyzer/dart/element/nullability_suffix.dart';
import 'package:analyzer/dart/element/type.dart';
import 'package:analyzer/dart/element/type_system.dart';
import 'package:meta/meta.dart';
import 'package:source_gen/source_gen.dart';
import 'package:source_span/source_span.dart';

import '../../compiler.dart';

const _scannerChecker = TypeChecker.fromUrl(
  'package:re2dart/src/runtime/scanner.dart#Scanner',
);
const _scannerConfigChecker = TypeChecker.fromUrl(
  'package:re2dart/src/annotations.dart#ScannerConfig',
);
const _scanRuleChecker = TypeChecker.fromUrl(
  'package:re2dart/src/annotations.dart#ScanRule',
);
const _fileSpanChecker = TypeChecker.typeNamedLiterally(
  'FileSpan',
  inPackage: 'source_span',
);
const _sourceSpanChecker = TypeChecker.typeNamedLiterally(
  'SourceSpan',
  inPackage: 'source_span',
);
const _bigIntChecker = TypeChecker.fromUrl('dart:core#BigInt');
const _dateTimeChecker = TypeChecker.fromUrl('dart:core#DateTime');

/// Effective `@ScannerConfig` values extracted from a scanner class.
@immutable
final class ScannerConfigSpec {
  /// Creates a scanner configuration specification.
  const ScannerConfigSpec({
    this.mode = ScannerMode.code,
    this.unicode = true,
    this.codeStrategy = CodeStrategy.loopSwitch,
    this.tableLayout = TableLayout.auto,
    this.maxRepeat = 1000,
    this.maxTnfaStates,
    this.maxTdfaStates,
  });

  /// Selected Dart output backend (`code`, `table`, or `regexp`).
  final ScannerMode mode;

  /// Whether patterns are compiled in Unicode (`unicode: true`) mode.
  final bool unicode;

  /// Direct-code backend strategy when [mode] is [ScannerMode.code].
  final CodeStrategy codeStrategy;

  /// Table compression layout when [mode] is [ScannerMode.table].
  final TableLayout tableLayout;

  /// Maximum bounded quantifier repetition count.
  final int maxRepeat;

  /// Optional maximum Thompson TNFA state budget.
  final int? maxTnfaStates;

  /// Optional maximum LA-TDFA state budget.
  final int? maxTdfaStates;
}

/// Optional global overrides supplied by `build.yaml` or CLI flags.
@immutable
final class ScannerConfigOverrides {
  /// Creates global scanner configuration overrides.
  const ScannerConfigOverrides({
    this.mode,
    this.codeStrategy,
    this.tableLayout,
  });

  /// Parses `build.yaml` builder options (`mode`, `code_strategy`,
  /// `table_layout`, and camelCase equivalents).
  ///
  /// Throws [ArgumentError] if any unknown key or invalid option value is
  /// provided.
  factory ScannerConfigOverrides.fromMap(Map<String, Object?> config) {
    ScannerMode? mode;
    CodeStrategy? codeStrategy;
    TableLayout? tableLayout;
    var sawCodeStrategy = false;
    var sawTableLayout = false;

    for (final entry in config.entries) {
      final key = entry.key;
      final raw = entry.value;
      if (raw == null) {
        continue;
      }
      if (raw is! String) {
        throw ArgumentError.value(
          raw,
          key,
          'Expected a String option value.',
        );
      }
      switch (key) {
        case 'mode':
          mode = parseScannerModeOption(raw, optionName: key);
        case 'code_strategy' || 'codeStrategy':
          if (sawCodeStrategy) {
            throw ArgumentError.value(
              raw,
              key,
              'Duplicate code strategy option.',
            );
          }
          sawCodeStrategy = true;
          codeStrategy = parseCodeStrategyOption(raw, optionName: key);
        case 'table_layout' ||
            'tableLayout' ||
            'table_compression' ||
            'tableCompression':
          if (sawTableLayout) {
            throw ArgumentError.value(
              raw,
              key,
              'Duplicate table layout option.',
            );
          }
          sawTableLayout = true;
          tableLayout = parseTableLayoutOption(raw, optionName: key);
        default:
          throw ArgumentError.value(
            raw,
            key,
            'Unknown re2dart builder option "$key". '
            'Supported options: mode, code_strategy, table_layout.',
          );
      }
    }

    return ScannerConfigOverrides(
      mode: mode,
      codeStrategy: codeStrategy,
      tableLayout: tableLayout,
    );
  }

  /// Overridden Dart output mode, or `null` to keep `@ScannerConfig.mode`.
  final ScannerMode? mode;

  /// Overridden direct-code strategy, or `null` to keep
  /// `@ScannerConfig.codeStrategy`.
  final CodeStrategy? codeStrategy;

  /// Overridden table layout, or `null` to keep `@ScannerConfig.tableLayout`.
  final TableLayout? tableLayout;

  /// Applies non-null overrides on top of [base].
  ScannerConfigSpec applyTo(ScannerConfigSpec base) => ScannerConfigSpec(
    mode: mode ?? base.mode,
    unicode: base.unicode,
    codeStrategy: codeStrategy ?? base.codeStrategy,
    tableLayout: tableLayout ?? base.tableLayout,
    maxRepeat: base.maxRepeat,
    maxTnfaStates: base.maxTnfaStates,
    maxTdfaStates: base.maxTdfaStates,
  );
}

/// Parses a [ScannerMode] name (`code`, `table`, `regexp`) for CLI options,
/// throwing [FormatException] on invalid values.
ScannerMode tryParseScannerModeOption(
  String value, {
  String optionName = 'mode',
}) => switch (value) {
  'code' => ScannerMode.code,
  'table' => ScannerMode.table,
  'regexp' => ScannerMode.regexp,
  _ => throw FormatException(
    'Invalid value "$value" for $optionName '
    '(expected one of: code, table, regexp).',
  ),
};

/// Parses a [ScannerMode] name (`code`, `table`, `regexp`).
ScannerMode parseScannerModeOption(
  String value, {
  String optionName = 'mode',
}) => switch (value) {
  'code' => ScannerMode.code,
  'table' => ScannerMode.table,
  'regexp' => ScannerMode.regexp,
  _ => throw ArgumentError.value(
    value,
    optionName,
    'Expected one of: code, table, regexp.',
  ),
};

/// Parses a [CodeStrategy] name (camelCase or snake_case) for CLI options,
/// throwing [FormatException] on invalid values.
CodeStrategy tryParseCodeStrategyOption(
  String value, {
  String optionName = 'code_strategy',
}) => switch (value) {
  'loopSwitch' || 'loop_switch' || 'loop-switch' => CodeStrategy.loopSwitch,
  'nestedIfs' || 'nested_ifs' || 'nested-ifs' => CodeStrategy.nestedIfs,
  'classSwitch' || 'class_switch' || 'class-switch' => CodeStrategy.classSwitch,
  'stateFunctions' ||
  'state_functions' ||
  'state-functions' => CodeStrategy.stateFunctions,
  _ => throw FormatException(
    'Invalid value "$value" for $optionName '
    '(expected one of: loopSwitch, nestedIfs, classSwitch, stateFunctions).',
  ),
};

/// Parses a [CodeStrategy] name (camelCase or snake_case).
CodeStrategy parseCodeStrategyOption(
  String value, {
  String optionName = 'code_strategy',
}) => switch (value) {
  'loopSwitch' || 'loop_switch' || 'loop-switch' => CodeStrategy.loopSwitch,
  'nestedIfs' || 'nested_ifs' || 'nested-ifs' => CodeStrategy.nestedIfs,
  'classSwitch' || 'class_switch' || 'class-switch' => CodeStrategy.classSwitch,
  'stateFunctions' ||
  'state_functions' ||
  'state-functions' => CodeStrategy.stateFunctions,
  _ => throw ArgumentError.value(
    value,
    optionName,
    'Expected one of: code, table, regexp.',
  ),
};

/// Parses a [TableLayout] name (camelCase or snake_case) for CLI options,
/// throwing [FormatException] on invalid values.
TableLayout tryParseTableLayoutOption(
  String value, {
  String optionName = 'table_layout',
}) => switch (value) {
  'auto' => TableLayout.auto,
  'equivalenceStride' ||
  'equivalence_stride' ||
  'equivalence-stride' => TableLayout.equivalenceStride,
  'rowDisplacement' ||
  'row_displacement' ||
  'row-displacement' => TableLayout.rowDisplacement,
  _ => throw FormatException(
    'Invalid value "$value" for $optionName '
    '(expected one of: auto, equivalenceStride, rowDisplacement).',
  ),
};

/// Parses a [TableLayout] name (camelCase or snake_case).
TableLayout parseTableLayoutOption(
  String value, {
  String optionName = 'table_layout',
}) => switch (value) {
  'auto' => TableLayout.auto,
  'equivalenceStride' ||
  'equivalence_stride' ||
  'equivalence-stride' => TableLayout.equivalenceStride,
  'rowDisplacement' ||
  'row_displacement' ||
  'row-displacement' => TableLayout.rowDisplacement,
  _ => throw ArgumentError.value(
    value,
    optionName,
    'Expected one of: auto, equivalenceStride, rowDisplacement.',
  ),
};

/// Validated and compiled `Scanner<T>` specification extracted from an
/// analyzer [LibraryElement].
@immutable
final class ExtractedScanner {
  /// Creates an extracted scanner specification.
  ExtractedScanner({
    required this.classElement,
    required this.declaredConfig,
    required this.effectiveConfig,
    required List<RuleSpec> rules,
    required List<MethodElement> ruleMethods,
    required this.compiled,
    required this.binding,
  }) : rules = List<RuleSpec>.unmodifiable(rules),
       ruleMethods = List<MethodElement>.unmodifiable(ruleMethods);

  /// User's abstract `Scanner<T>` class element.
  final ClassElement classElement;

  /// Configuration read from `@ScannerConfig` on [classElement] (or defaults).
  final ScannerConfigSpec declaredConfig;

  /// Effective configuration after applying [ScannerConfigOverrides].
  final ScannerConfigSpec effectiveConfig;

  /// Extracted rule specifications in lexical declaration order.
  final List<RuleSpec> rules;

  /// Action method elements aligned 1-to-1 with [rules].
  final List<MethodElement> ruleMethods;

  /// Compiled LA-TDFA automaton and static analysis metadata.
  final CompiledScanner compiled;

  /// Validated Dart class & parameter binding specification.
  final ScannerBindingSpec binding;
}

/// Extracts, validates, and compiles all `Scanner<T>` classes in [library].
///
/// Throws [InvalidGenerationSourceError] with source location details on any
/// invalid scanner declaration, unsupported parameter type, optional-capture
/// nullability mismatch, invalid typed capture pattern (including shortest
/// counterexample witness), non-regular regex syntax error, shadowed rule, or
/// empty-matching rule.
List<ExtractedScanner> extractScannersFromLibrary(
  LibraryElement library, {
  ScannerConfigOverrides overrides = const ScannerConfigOverrides(),
}) {
  final parsedLib = _parsedLibraryFor(library);
  final fragmentOrder = _buildFragmentOrder(library);

  // 1. Reject misplaced `@ScanRule` and `@ScannerConfig` on top-level
  //    declarations, enums, extensions, extension types, and mixins.
  _validateNonClassDeclarations(library);

  final classes = <ClassElement>[
    for (final cls in library.classes)
      if (!_isGeneratedFragment(cls.firstFragment)) cls,
  ]..sort((a, b) => _compareDeclarationOrder(a, b, fragmentOrder));

  final extracted = <ExtractedScanner>[];
  final seenGeneratedNames = <String, ClassElement>{};

  for (final cls in classes) {
    if (_exactAnnotations(cls, _scanRuleChecker).isNotEmpty) {
      throw InvalidGenerationSourceError(
        '@ScanRule can only be placed on instance methods, not class '
        '"${cls.name}".',
        element: cls,
      );
    }

    final scannerSuper = _findScannerSupertypeInChain(cls);
    final anyScannerInterface = _findScannerSupertype(cls);
    final hasScannerConfig = _exactAnnotations(
      cls,
      _scannerConfigChecker,
    ).isNotEmpty;
    final hasOwnScanRule = _interfaceHasAnyScanRule(cls);

    if (scannerSuper == null) {
      if (anyScannerInterface != null && (hasScannerConfig || hasOwnScanRule)) {
        throw InvalidGenerationSourceError(
          'Class "${cls.name}" implements Scanner<T> but must extend '
          'Scanner<T> to generate a scanner implementation.',
          element: cls,
        );
      }
      if (hasScannerConfig || hasOwnScanRule) {
        throw InvalidGenerationSourceError(
          'Class "${cls.name}" uses @ScannerConfig or @ScanRule but does not '
          'extend Scanner<T>.',
          element: cls,
        );
      }
      continue;
    }

    final hasGenFactory = _hasGeneratedRedirectingFactory(cls, parsedLib);
    final hasInheritedRule = _hasInheritedScanRule(cls);

    // Hand-written concrete helper subclasses (e.g. `_EmptyScanner extends
    // MyScanner`) without `@ScannerConfig`, `@ScanRule`, or a generated
    // redirecting factory do not trigger code generation.
    if (!cls.isAbstract &&
        !hasScannerConfig &&
        !hasOwnScanRule &&
        !hasGenFactory) {
      continue;
    }

    // Intermediate helper base classes without `@ScannerConfig`, own
    // `@ScanRule`s, or a generated redirecting factory are skipped when either
    // generic (`abstract class Base<U> extends Scanner<U>`) or subclassed by
    // another class in the same library (`abstract class Mid extends
    // Scanner<int>` + `abstract class Leaf extends Mid`).
    if (!hasScannerConfig && !hasOwnScanRule && !hasGenFactory) {
      if (cls.typeParameters.isNotEmpty) {
        continue;
      }
      final isSubclassedInLibrary = classes.any(
        (other) => other != cls && _isStrictSubtypeOf(other, cls),
      );
      if (isSubclassedInLibrary) {
        continue;
      }
      final isDirectScannerSubclass =
          cls.supertype != null &&
          _scannerChecker.isExactlyType(cls.supertype!);
      if (!isDirectScannerSubclass && !hasInheritedRule) {
        continue;
      }
    }

    final scanner = _extractSingleScanner(
      library: library,
      parsedLib: parsedLib,
      cls: cls,
      scannerSuper: scannerSuper,
      overrides: overrides,
    );

    final genName = scanner.binding.generatedClassName;
    final prevCls = seenGeneratedNames[genName];
    if (prevCls != null) {
      throw InvalidGenerationSourceError(
        'Scanner class "${cls.name}" generates "$genName", which collides with '
        'generated class for "${prevCls.name}" in the same library.',
        element: cls,
      );
    }
    seenGeneratedNames[genName] = cls;
    extracted.add(scanner);
  }

  return extracted;
}

ParsedLibraryResult? _parsedLibraryFor(LibraryElement library) {
  if (library.isInSdk) return null;
  final result = library.session.getParsedLibraryByElement(library);
  return result is ParsedLibraryResult ? result : null;
}

Map<LibraryFragment, int> _buildFragmentOrder(
  LibraryElement library,
) => <LibraryFragment, int>{
  for (var i = 0; i < library.fragments.length; i++) library.fragments[i]: i,
};

int _compareDeclarationOrder(
  Element a,
  Element b,
  Map<LibraryFragment, int> fragmentOrder,
) {
  final fa = a.firstFragment;
  final fb = b.firstFragment;
  final idxA = fragmentOrder[fa.libraryFragment] ?? 0;
  final idxB = fragmentOrder[fb.libraryFragment] ?? 0;
  if (idxA != idxB) {
    return idxA.compareTo(idxB);
  }
  return fa.offset.compareTo(fb.offset);
}

void _validateNonClassDeclarations(LibraryElement library) {
  void rejectBothOn(Element element, String kindLabel) {
    if (_isGeneratedFragment(element.firstFragment)) return;
    if (_exactAnnotations(element, _scannerConfigChecker).isNotEmpty) {
      throw InvalidGenerationSourceError(
        '@ScannerConfig can only be applied to an abstract Scanner<T> '
        'subclass, not $kindLabel.',
        element: element,
      );
    }
    if (_exactAnnotations(element, _scanRuleChecker).isNotEmpty) {
      throw InvalidGenerationSourceError(
        '@ScanRule can only be applied to instance methods of an abstract '
        'Scanner<T> subclass or mixin, not $kindLabel.',
        element: element,
      );
    }
  }

  for (final fn in library.topLevelFunctions) {
    rejectBothOn(fn, 'top-level function "${fn.name}"');
  }
  for (final v in library.topLevelVariables) {
    if (!v.isOriginDeclaration) continue;
    rejectBothOn(v, 'top-level variable "${v.name}"');
  }
  for (final g in library.getters) {
    if (!g.isOriginDeclaration) continue;
    rejectBothOn(g, 'top-level getter "${g.name}"');
  }
  for (final s in library.setters) {
    if (!s.isOriginDeclaration) continue;
    rejectBothOn(s, 'top-level setter "${s.name}"');
  }
  for (final ta in library.typeAliases) {
    rejectBothOn(ta, 'typedef "${ta.name}"');
  }

  void rejectContainerAndAllMembers(
    InstanceElement container,
    String containerLabel,
  ) {
    if (_isGeneratedFragment(container.firstFragment)) return;
    rejectBothOn(container, '$containerLabel "${container.name}"');
    for (final f in container.fields) {
      if (!f.isOriginDeclaration) continue;
      rejectBothOn(
        f,
        'field "${f.name}" on $containerLabel "${container.name}"',
      );
    }
    for (final g in container.getters) {
      if (!g.isOriginDeclaration) continue;
      rejectBothOn(
        g,
        'getter "${g.name}" on $containerLabel "${container.name}"',
      );
    }
    for (final s in container.setters) {
      if (!s.isOriginDeclaration) continue;
      rejectBothOn(
        s,
        'setter "${s.name}" on $containerLabel "${container.name}"',
      );
    }
    for (final m in container.methods) {
      if (!m.isOriginDeclaration) continue;
      rejectBothOn(
        m,
        'method "${m.name}" on $containerLabel "${container.name}"',
      );
    }
    if (container is InterfaceElement) {
      for (final c in container.constructors) {
        if (!c.isOriginDeclaration) continue;
        rejectBothOn(c, 'constructor on $containerLabel "${container.name}"');
      }
    }
  }

  for (final e in library.enums) {
    rejectContainerAndAllMembers(e, 'enum');
  }
  for (final ext in library.extensions) {
    rejectContainerAndAllMembers(ext, 'extension');
  }
  for (final extType in library.extensionTypes) {
    rejectContainerAndAllMembers(extType, 'extension type');
  }

  // Mixins cannot carry `@ScannerConfig` or `@ScanRule` on non-methods, but
  // MAY declare valid synchronous `@ScanRule` instance methods to mix into
  // `Scanner<T>` classes.
  for (final mix in library.mixins) {
    if (_isGeneratedFragment(mix.firstFragment)) continue;
    rejectBothOn(mix, 'mixin "${mix.name}"');
    _rejectInvalidNonMethodScanRules(mix);
    for (final method in mix.methods) {
      if (!method.isOriginDeclaration) continue;
      if (_exactAnnotations(method, _scannerConfigChecker).isNotEmpty) {
        throw InvalidGenerationSourceError(
          '@ScannerConfig can only be applied to an abstract Scanner<T> '
          'subclass, not method "${method.name}".',
          element: method,
        );
      }
      final anns = _exactAnnotationsWithIndex(method, _scanRuleChecker);
      if (anns.isEmpty) continue;
      _validateRuleMethodShape(method, anns.length);
      for (final param in method.formalParameters) {
        if (param.hasDefaultValue) {
          final nonNull = library.typeSystem.promoteToNonNull(param.type);
          throw InvalidGenerationSourceError(
            '@ScanRule parameter "${param.name}" on "${method.name}" cannot '
            'declare a default value because generated scanners always pass '
            'captured arguments explicitly; use '
            '"${nonNull.getDisplayString()}?" and '
            '`${param.name} ?? <default>` in the method body.',
            element: param,
          );
        }
      }
    }
  }
}

void _rejectInvalidNonMethodScanRules(InterfaceElement container) {
  for (final f in container.fields) {
    if (!f.isOriginDeclaration) continue;
    if (_exactAnnotations(f, _scanRuleChecker).isNotEmpty) {
      throw InvalidGenerationSourceError(
        '@ScanRule can only be placed on instance methods, not field '
        '"${f.name}".',
        element: f,
      );
    }
    if (_exactAnnotations(f, _scannerConfigChecker).isNotEmpty) {
      throw InvalidGenerationSourceError(
        '@ScannerConfig can only be placed on an abstract Scanner<T> subclass, '
        'not field "${f.name}".',
        element: f,
      );
    }
  }
  for (final g in container.getters) {
    if (!g.isOriginDeclaration) continue;
    if (_exactAnnotations(g, _scanRuleChecker).isNotEmpty) {
      throw InvalidGenerationSourceError(
        '@ScanRule can only be placed on methods, not getter "${g.name}".',
        element: g,
      );
    }
    if (_exactAnnotations(g, _scannerConfigChecker).isNotEmpty) {
      throw InvalidGenerationSourceError(
        '@ScannerConfig can only be placed on an abstract Scanner<T> subclass, '
        'not getter "${g.name}".',
        element: g,
      );
    }
  }
  for (final s in container.setters) {
    if (!s.isOriginDeclaration) continue;
    if (_exactAnnotations(s, _scanRuleChecker).isNotEmpty) {
      throw InvalidGenerationSourceError(
        '@ScanRule can only be placed on methods, not setter "${s.name}".',
        element: s,
      );
    }
    if (_exactAnnotations(s, _scannerConfigChecker).isNotEmpty) {
      throw InvalidGenerationSourceError(
        '@ScannerConfig can only be placed on an abstract Scanner<T> subclass, '
        'not setter "${s.name}".',
        element: s,
      );
    }
  }
  for (final c in container.constructors) {
    if (!c.isOriginDeclaration) continue;
    if (_exactAnnotations(c, _scanRuleChecker).isNotEmpty) {
      throw InvalidGenerationSourceError(
        '@ScanRule can only be placed on methods, not constructors.',
        element: c,
      );
    }
    if (_exactAnnotations(c, _scannerConfigChecker).isNotEmpty) {
      throw InvalidGenerationSourceError(
        '@ScannerConfig can only be placed on an abstract Scanner<T> subclass, '
        'not constructors.',
        element: c,
      );
    }
  }
}

void _validateRuleMethodShape(MethodElement method, int scanRuleCount) {
  final decl = method.baseElement;
  if (_exactAnnotations(decl, _scannerConfigChecker).isNotEmpty) {
    throw InvalidGenerationSourceError(
      '@ScannerConfig can only be placed on an abstract Scanner<T> subclass, '
      'not method "${decl.name}".',
      element: decl,
    );
  }
  if (scanRuleCount > 1) {
    throw InvalidGenerationSourceError(
      'Method "${decl.name}" cannot have multiple @ScanRule annotations.',
      element: decl,
    );
  }
  if (decl.isOperator) {
    throw InvalidGenerationSourceError(
      '@ScanRule can only be placed on regular instance methods, not '
      'operator "${decl.name}".',
      element: decl,
    );
  }
  if (decl.isStatic) {
    throw InvalidGenerationSourceError(
      '@ScanRule method "${decl.name}" must be an instance method, not static.',
      element: decl,
    );
  }
  if (decl.isAbstract) {
    throw InvalidGenerationSourceError(
      '@ScanRule method "${decl.name}" must have a method body.',
      element: decl,
    );
  }
  if (decl.typeParameters.isNotEmpty) {
    throw InvalidGenerationSourceError(
      '@ScanRule method "${decl.name}" cannot declare type parameters.',
      element: decl,
    );
  }
  if (decl.fragments.any((f) => f.isAsynchronous || f.isGenerator)) {
    throw InvalidGenerationSourceError(
      '@ScanRule method "${decl.name}" must be synchronous '
      '(async, async*, and sync* are not supported in scan()).',
      element: decl,
    );
  }
  final methodName = decl.name;
  if (methodName == null || methodName.isEmpty) {
    throw InvalidGenerationSourceError(
      '@ScanRule method must have a valid identifier name.',
      element: decl,
    );
  }
}

bool _isGeneratedFragment(Fragment fragment) {
  final shortName = fragment.libraryFragment?.source.shortName ?? '';
  return shortName.endsWith('.g.dart') || shortName.endsWith('.g.part');
}

InterfaceType? _findScannerSupertype(ClassElement cls) {
  for (final supertype in cls.thisType.allSupertypes) {
    if (_scannerChecker.isExactlyType(supertype)) {
      return supertype;
    }
  }
  return null;
}

InterfaceType? _findScannerSupertypeInChain(ClassElement cls) {
  final visited = <InterfaceElement>{};
  var current = cls.thisType.superclass;
  while (current != null && visited.add(current.element)) {
    if (_scannerChecker.isExactlyType(current)) {
      return current;
    }
    current = current.superclass;
  }
  return null;
}

bool _isStrictSubtypeOf(ClassElement sub, ClassElement sup) {
  for (final st in sub.thisType.allSupertypes) {
    if (st.element == sup) {
      return true;
    }
  }
  return false;
}

bool _interfaceHasAnyScanRule(InterfaceElement container) {
  for (final m in container.methods) {
    if (!m.isOriginDeclaration) continue;
    if (_exactAnnotations(m, _scanRuleChecker).isNotEmpty) return true;
  }
  for (final f in container.fields) {
    if (!f.isOriginDeclaration) continue;
    if (_exactAnnotations(f, _scanRuleChecker).isNotEmpty) return true;
  }
  for (final g in container.getters) {
    if (!g.isOriginDeclaration) continue;
    if (_exactAnnotations(g, _scanRuleChecker).isNotEmpty) return true;
  }
  for (final s in container.setters) {
    if (!s.isOriginDeclaration) continue;
    if (_exactAnnotations(s, _scanRuleChecker).isNotEmpty) return true;
  }
  for (final c in container.constructors) {
    if (!c.isOriginDeclaration) continue;
    if (_exactAnnotations(c, _scanRuleChecker).isNotEmpty) return true;
  }
  return false;
}

bool _hasInheritedScanRule(ClassElement cls) {
  for (final superType in _orderedHierarchyBelowScanner(cls)) {
    if (superType.element == cls) continue;
    if (_interfaceHasAnyScanRule(superType.element)) {
      return true;
    }
  }
  return false;
}

/// Returns the instantiated supertypes (superclasses and applied mixins) below
/// `Scanner<T>` in base-first linearization order, ending with `cls.thisType`.
List<InterfaceType> _orderedHierarchyBelowScanner(ClassElement cls) {
  final superChain = <InterfaceType>[];
  final visitedChain = <InterfaceElement>{};
  var cur = cls.thisType;
  while (!cur.isDartCoreObject &&
      !_scannerChecker.isExactlyType(cur) &&
      visitedChain.add(cur.element)) {
    superChain.add(cur);
    final next = cur.superclass;
    if (next == null) break;
    cur = next;
  }

  final ordered = <InterfaceType>[];
  final emitted = <InterfaceElement>{};
  for (final classType in superChain.reversed) {
    for (final mixType in classType.mixins) {
      if (emitted.add(mixType.element)) {
        ordered.add(mixType);
      }
    }
    if (emitted.add(classType.element)) {
      ordered.add(classType);
    }
  }
  return ordered;
}

bool _isRedirectingToExistingNonGeneratedClass(
  ConstructorElement ctor,
  ConstructorName redirected,
) {
  final resolvedTarget = ctor.redirectedConstructor;
  if (resolvedTarget != null) {
    final targetCls = resolvedTarget.enclosingElement;
    if (!_isGeneratedFragment(targetCls.firstFragment)) {
      return true;
    }
    return false;
  }

  final prefixNode = redirected.type.importPrefix;
  if (prefixNode != null) {
    final prefixElem = ctor.firstFragment.libraryFragment.scope
        .lookup(prefixNode.name.lexeme)
        .getter;
    if (prefixElem is PrefixElement) {
      final looked = prefixElem.scope
          .lookup(redirected.type.name.lexeme)
          .getter;
      if (looked != null && !_isGeneratedFragment(looked.firstFragment)) {
        return true;
      }
    }
    return false;
  }

  final targetName = redirected.type.name.lexeme;
  final looked = ctor.firstFragment.libraryFragment.scope
      .lookup(targetName)
      .getter;
  if (looked != null && !_isGeneratedFragment(looked.firstFragment)) {
    return true;
  }
  return false;
}

bool _hasGeneratedRedirectingFactory(
  ClassElement cls,
  ParsedLibraryResult? parsedLib,
) {
  for (final ctor in cls.constructors) {
    if (!ctor.isFactory || !ctor.isOriginDeclaration) continue;
    final decl = parsedLib?.getFragmentDeclaration(ctor.firstFragment);
    final node = decl?.node;
    if (node is ConstructorDeclaration) {
      final redirected = node.redirectedConstructor;
      if (redirected != null &&
          !_isRedirectingToExistingNonGeneratedClass(ctor, redirected)) {
        return true;
      }
    }
  }
  return false;
}

ExtractedScanner _extractSingleScanner({
  required LibraryElement library,
  required ParsedLibraryResult? parsedLib,
  required ClassElement cls,
  required InterfaceType scannerSuper,
  required ScannerConfigOverrides overrides,
}) {
  final className = cls.name;
  if (className == null || className.isEmpty) {
    throw InvalidGenerationSourceError(
      'Scanner class must have a name.',
      element: cls,
    );
  }

  if (!cls.isAbstract) {
    throw InvalidGenerationSourceError(
      'Scanner class "$className" must be declared abstract.',
      element: cls,
    );
  }

  if (cls.typeParameters.isNotEmpty) {
    throw InvalidGenerationSourceError(
      'Generic scanner class "$className" is not supported; specify a concrete '
      'token type in Scanner<T>.',
      element: cls,
    );
  }

  // 1. Extract `@ScannerConfig` (own annotation if present, else nearest
  //    inherited `@ScannerConfig` on a base scanner class, else defaults).
  final ownConfigAnnotations = _exactAnnotations(cls, _scannerConfigChecker);
  if (ownConfigAnnotations.length > 1) {
    throw InvalidGenerationSourceError(
      'Scanner class "$className" cannot have multiple @ScannerConfig '
      'annotations.',
      element: cls,
    );
  }
  var declaredConfig = const ScannerConfigSpec();
  if (ownConfigAnnotations.isNotEmpty) {
    declaredConfig = _readScannerConfig(ownConfigAnnotations.single.$2, cls);
  } else {
    for (final sup in _orderedHierarchyBelowScanner(cls).reversed) {
      if (sup.element == cls) continue;
      final inheritedCfg = _exactAnnotations(
        sup.element,
        _scannerConfigChecker,
      );
      if (inheritedCfg.length > 1) {
        throw InvalidGenerationSourceError(
          'Base scanner class "${sup.element.name}" cannot have multiple '
          '@ScannerConfig annotations.',
          element: sup.element,
        );
      }
      if (inheritedCfg.isNotEmpty && sup.element is ClassElement) {
        declaredConfig = _readScannerConfig(
          inheritedCfg.single.$2,
          sup.element as ClassElement,
        );
        break;
      }
    }
  }
  final effectiveConfig = overrides.applyTo(declaredConfig);

  // 2. Reject `@ScanRule` / `@ScannerConfig` on fields, getters, setters, or
  //    constructors across the scanner hierarchy.
  for (final supType in _orderedHierarchyBelowScanner(cls)) {
    _rejectInvalidNonMethodScanRules(supType.element);
  }

  // 3. Extract token type `T` from `Scanner<T>` formatted in `library` scope.
  final tokenDartType = scannerSuper.typeArguments.single;
  final isVoidScanner = tokenDartType is VoidType;
  final tokenTypeDisplay = isVoidScanner
      ? 'void'
      : _formatTokenTypeForScanner(tokenDartType, library, cls: cls);

  // 4. Discover generated class name & generative constructor bindings.
  final (generatedClassName, ctorName, hasSourceUrl, ctorParams) =
      _extractConstructorBinding(cls, parsedLib, library.typeSystem);

  // 5. Collect `@ScanRule` methods across superclasses/mixins (base-first in
  //    declaration order) followed by `cls` own methods, letting subclass
  //    overrides replace superclass rules of the same name.
  final collectedRules =
      <String, (MethodElement, int, ElementAnnotation, DartObject)>{};
  for (final hierarchyType in _orderedHierarchyBelowScanner(cls)) {
    final containerLib = hierarchyType.element.library;
    final fragOrder = _buildFragmentOrder(containerLib);
    final declaredMethods =
        <MethodElement>[
          for (final m in hierarchyType.methods)
            if (m.baseElement.isOriginDeclaration) m,
        ]..sort(
          (a, b) =>
              _compareDeclarationOrder(a.baseElement, b.baseElement, fragOrder),
        );

    for (final method in declaredMethods) {
      final baseMethod = method.baseElement;
      if (_exactAnnotations(baseMethod, _scannerConfigChecker).isNotEmpty) {
        throw InvalidGenerationSourceError(
          '@ScannerConfig can only be placed on an abstract Scanner<T> '
          'subclass, not method "${baseMethod.name}".',
          element: baseMethod,
        );
      }
      final anns = _exactAnnotationsWithIndex(baseMethod, _scanRuleChecker);
      if (anns.isEmpty) {
        // If a subclass overrides an inherited `@ScanRule` method without
        // repeating `@ScanRule`, validate the override's shape and update the
        // effective instantiated `MethodElement` while keeping the base rule's
        // `@ScanRule` pattern.
        final existingName = baseMethod.name;
        if (existingName != null && collectedRules.containsKey(existingName)) {
          _validateRuleMethodShape(method, 1);
          final prev = collectedRules[existingName]!;
          collectedRules[existingName] = (method, prev.$2, prev.$3, prev.$4);
        }
        continue;
      }

      _validateRuleMethodShape(method, anns.length);
      final methodName = baseMethod.name!;

      if (!baseMethod.isAccessibleIn(library)) {
        throw InvalidGenerationSourceError(
          'Inherited @ScanRule method "$methodName" on '
          '"${hierarchyType.element.name}" is private to '
          '"${containerLib.uri}" and cannot be called from generated code in '
          '"${library.uri}".',
          element: cls,
        );
      }

      final (annIdx, ea, obj) = anns.single;
      collectedRules[methodName] = (method, annIdx, ea, obj);
    }
  }

  final rules = <RuleSpec>[];
  final ruleMethods = <MethodElement>[];
  final ruleReturnKinds = <RuleReturnKind>[];

  final typeSystem = library.typeSystem;
  final typeProvider = library.typeProvider;
  final nullableTokenType = isVoidScanner
      ? null
      : typeSystem.leastUpperBound(tokenDartType, typeProvider.nullType);

  for (final entry in collectedRules.entries) {
    final methodName = entry.key;
    final (method, annIdx, _, obj) = entry.value;
    final baseMethod = method.baseElement;
    final methodParsedLib = baseMethod.library == library
        ? parsedLib
        : _parsedLibraryFor(baseMethod.library);

    final returnKind = _classifyReturnKind(
      method: method,
      library: library,
      tokenDartType: tokenDartType,
      nullableTokenType: nullableTokenType,
      isVoidScanner: isVoidScanner,
    );

    final spec = _readRuleSpec(
      method: baseMethod,
      methodName: methodName,
      annotationObject: obj,
      config: effectiveConfig,
      parsedLib: methodParsedLib,
      annotationIndex: annIdx,
    );

    rules.add(spec);
    ruleMethods.add(method);
    ruleReturnKinds.add(returnKind);
  }

  if (rules.isEmpty) {
    throw InvalidGenerationSourceError(
      'Scanner class "$className" must declare at least one @ScanRule method.',
      element: cls,
    );
  }

  // 6. Compile all rules through the pure-Dart LA-TDFA compiler to validate
  //    shadowing, empty-string loops, state budgets, and capture nullability.
  final CompiledScanner compiled;
  try {
    compiled = compileScanner(
      rules,
      unicode: effectiveConfig.unicode,
      matchPolicy: MatchPolicy.longestMatch,
      maxRepeat: effectiveConfig.maxRepeat,
      maxTnfaStates: effectiveConfig.maxTnfaStates ?? 100000,
      maxTdfaStates: effectiveConfig.maxTdfaStates ?? 50000,
      allowEmptyMatch: false,
      checkShadowing: true,
    );
  } on ScannerCompileException catch (e) {
    final ruleIdx = e.ruleName == null
        ? -1
        : rules.indexWhere((r) => r.name == e.ruleName);
    if (ruleIdx >= 0) {
      throw InvalidGenerationSourceError(
        e.message,
        element: ruleMethods[ruleIdx].baseElement,
      );
    }
    throw InvalidGenerationSourceError(e.message, element: cls);
  } on SourceSpanFormatException catch (e) {
    throw InvalidGenerationSourceError(e.message, element: cls);
  }

  // 7. Validate & bind named capture parameters on each `@ScanRule` method.
  final actionBindings = <RuleActionBinding>[];
  for (var ruleId = 0; ruleId < rules.length; ruleId++) {
    final method = ruleMethods[ruleId];
    final baseMethod = method.baseElement;
    final ruleSpec = rules[ruleId];
    final parsedAst = compiled.parsedRules[ruleId];
    final nonNullGroups = compiled.nonNullCaptureGroups(ruleId);
    final namedCaptures = <String, CaptureNode>{};
    _collectNamedCaptureNodes(parsedAst, namedCaptures);

    final formalParams = method.formalParameters;
    final baseParams = baseMethod.formalParameters;
    final paramBindings = <CaptureParamBinding>[];

    for (var pIdx = 0; pIdx < formalParams.length; pIdx++) {
      final param = formalParams[pIdx];
      final diagParam = pIdx < baseParams.length ? baseParams[pIdx] : param;
      final paramName = param.name;
      if (paramName == null || paramName.isEmpty) {
        throw InvalidGenerationSourceError(
          'Capture parameter on "${baseMethod.name}" must have a name matching '
          'a named capture group (?<name>...).',
          element: diagParam,
        );
      }

      final capNode = namedCaptures[paramName];
      if (capNode == null) {
        final available = namedCaptures.keys.isEmpty
            ? 'none'
            : namedCaptures.keys.map((k) => '(?<$k>...)').join(', ');
        throw InvalidGenerationSourceError(
          'Parameter "$paramName" on @ScanRule method "${baseMethod.name}" '
          'does not match any named capture group in the rule pattern '
          '(available named captures: $available).',
          element: diagParam,
        );
      }

      final paramType = param.type;
      final isParamNullable = typeSystem.isNullable(paramType);
      final nonNullType = typeSystem.promoteToNonNull(paramType);

      if (_dateTimeChecker.isExactlyType(nonNullType)) {
        throw InvalidGenerationSourceError(
          'Unsupported capture parameter type '
          '"${paramType.getDisplayString()}" for parameter "$paramName" on '
          '"${baseMethod.name}": DateTime auto-parsing is not supported; use '
          'String or FileSpan instead.',
          element: diagParam,
        );
      }

      final captureDartType = _classifyCaptureParamType(nonNullType);
      if (captureDartType == null) {
        throw InvalidGenerationSourceError(
          'Unsupported capture parameter type '
          '"${paramType.getDisplayString()}" for parameter "$paramName" on '
          '"${baseMethod.name}". Supported capture types are FileSpan, '
          'SourceSpan, String, int, double, and BigInt (plus nullable ? '
          'variants).',
          element: diagParam,
        );
      }

      if (diagParam.hasDefaultValue || param.hasDefaultValue) {
        throw InvalidGenerationSourceError(
          '@ScanRule parameter "$paramName" on "${baseMethod.name}" cannot '
          'declare a default value because generated scanners always pass '
          'captured arguments explicitly; use '
          '"${nonNullType.getDisplayString()}?" and `$paramName ?? <default>` '
          'in the method body.',
          element: diagParam,
        );
      }

      final isAlwaysCaptured = nonNullGroups.contains(capNode.index);
      if (!isAlwaysCaptured && !isParamNullable) {
        throw InvalidGenerationSourceError(
          'Capture group (?<$paramName>...) in "${baseMethod.name}" is '
          'optional and may not participate in every match, so parameter '
          '"$paramName" must be nullable (${nonNullType.getDisplayString()}?).',
          element: diagParam,
        );
      }

      var needsOverflowCheck = false;
      final subsetTarget = switch (captureDartType) {
        CaptureDartType.intType => CaptureTargetType.intType,
        CaptureDartType.doubleType => CaptureTargetType.doubleType,
        CaptureDartType.bigIntType => CaptureTargetType.bigIntType,
        CaptureDartType.fileSpan ||
        CaptureDartType.sourceSpan ||
        CaptureDartType.string => null,
      };

      if (subsetTarget != null) {
        final patDotAll = switch (ruleSpec.pattern) {
          RegexpRulePattern(:final dotAll) => dotAll,
          StringRulePattern() => false,
        };
        final subset = checkCaptureSubset(
          capNode.body,
          subsetTarget,
          unicode: effectiveConfig.unicode,
          caseSensitive: ruleSpec.pattern.caseSensitive,
          dotAll: patDotAll,
        );
        if (!subset.isValid) {
          final witnessLiteral = jsonEncode(subset.counterexample ?? '');
          final targetDisplay = nonNullType.getDisplayString();
          throw InvalidGenerationSourceError(
            'Capture "$paramName" on "${baseMethod.name}" is typed as '
            '"$targetDisplay", but its pattern can match counterexample '
            '$witnessLiteral which is not a valid $targetDisplay literal.',
            element: diagParam,
          );
        }
        if (captureDartType == CaptureDartType.intType) {
          needsOverflowCheck = !subset.isGuaranteed64BitInt;
        }
      }

      paramBindings.add(
        CaptureParamBinding(
          paramName: paramName,
          captureGroup: capNode.index,
          dartType: captureDartType,
          isNullable: !isAlwaysCaptured || isParamNullable,
          isNamed: param.isNamed,
          needsOverflowCheck: needsOverflowCheck,
        ),
      );
    }

    actionBindings.add(
      RuleActionBinding(
        methodName: baseMethod.name!,
        returnKind: ruleReturnKinds[ruleId],
        params: paramBindings,
      ),
    );
  }

  final binding = ScannerBindingSpec(
    className: className,
    generatedClassName: generatedClassName,
    tokenType: tokenTypeDisplay,
    isVoidScanner: isVoidScanner,
    constructorName: ctorName,
    hasSourceUrlParam: hasSourceUrl,
    constructorParams: ctorParams,
    rules: actionBindings,
  );

  return ExtractedScanner(
    classElement: cls,
    declaredConfig: declaredConfig,
    effectiveConfig: effectiveConfig,
    rules: rules,
    ruleMethods: <MethodElement>[for (final m in ruleMethods) m.baseElement],
    compiled: compiled,
    binding: binding,
  );
}

/// Formats `T` in `Scanner<T>` in the import scope of [library] so `.g.dart`
/// preserves import prefixes (`tok.Token`) and avoids `Null?` / nullable alias
/// `unnecessary_question_mark` diagnostics.
String _formatTokenTypeForScanner(
  DartType tokenDartType,
  LibraryElement library, {
  required ClassElement cls,
}) {
  if (tokenDartType.isDartCoreNull) {
    final neverType = library.typeProvider.neverType;
    final neverDisplay = _formatTypeInLibraryScope(
      neverType,
      library,
      ownerClass: cls,
    );
    return '$neverDisplay?';
  }
  return _formatTypeInLibraryScope(
    tokenDartType,
    library,
    ownerClass: cls,
    unaliasNullableTopLevel: true,
  );
}

String _formatTypeInLibraryScope(
  DartType type,
  LibraryElement library, {
  required ClassElement ownerClass,
  bool unaliasNullableTopLevel = false,
}) {
  if (type is VoidType) {
    return 'void';
  }
  if (type is DynamicType || type is InvalidType) {
    return 'dynamic';
  }

  final alias = type.alias;
  if (alias != null) {
    final skipTopAlias =
        unaliasNullableTopLevel &&
        library.typeSystem.isNullable(type) &&
        alias.nullabilitySuffix != NullabilitySuffix.question;
    if (!skipTopAlias) {
      final name = _qualifiedTypeElementName(
        alias.element,
        library,
        ownerClass: ownerClass,
      );
      final args = alias.typeArguments.isEmpty
          ? ''
          : '<${alias.typeArguments.map((t) => _formatTypeInLibraryScope(t, library, ownerClass: ownerClass)).join(', ')}>';
      final q = alias.nullabilitySuffix == NullabilitySuffix.question
          ? '?'
          : '';
      return '$name$args$q';
    }
  }

  if (type is NeverType) {
    final neverElem = type.element;
    final baseName = neverElem == null
        ? 'Never'
        : _qualifiedTypeElementName(neverElem, library, ownerClass: ownerClass);
    final q = type.nullabilitySuffix == NullabilitySuffix.question ? '?' : '';
    return '$baseName$q';
  }

  if (type is TypeParameterType) {
    final q = type.nullabilitySuffix == NullabilitySuffix.question ? '?' : '';
    return '${type.element.name}$q';
  }

  if (type is RecordType) {
    final pos = <String>[
      for (final f in type.positionalFields)
        _formatTypeInLibraryScope(f.type, library, ownerClass: ownerClass),
    ];
    final named = <String>[
      for (final f in type.namedFields)
        '${_formatTypeInLibraryScope(f.type, library, ownerClass: ownerClass)} '
            '${f.name}',
    ];
    final String body;
    if (pos.isEmpty && named.isEmpty) {
      body = '()';
    } else if (named.isEmpty && pos.length == 1) {
      body = '(${pos.single},)';
    } else if (named.isEmpty) {
      body = '(${pos.join(', ')})';
    } else if (pos.isEmpty) {
      body = '({${named.join(', ')}})';
    } else {
      body = '(${pos.join(', ')}, {${named.join(', ')}})';
    }
    final q = type.nullabilitySuffix == NullabilitySuffix.question ? '?' : '';
    return '$body$q';
  }

  if (type is FunctionType) {
    final retStr = _formatTypeInLibraryScope(
      type.returnType,
      library,
      ownerClass: ownerClass,
    );
    final typeParams = type.typeParameters.isEmpty
        ? ''
        : '<${type.typeParameters.map((tp) {
            final bound = tp.bound;
            if (bound == null) return tp.name ?? '';
            return '${tp.name} extends ${_formatTypeInLibraryScope(bound, library, ownerClass: ownerClass)}';
          }).join(', ')}>';
    final reqPos = <String>[];
    final optPos = <String>[];
    final named = <String>[];
    for (final p in type.formalParameters) {
      final pType = _formatTypeInLibraryScope(
        p.type,
        library,
        ownerClass: ownerClass,
      );
      if (p.isRequiredPositional) {
        reqPos.add(pType);
      } else if (p.isOptionalPositional) {
        optPos.add(pType);
      } else if (p.isNamed) {
        final req = p.isRequiredNamed ? 'required ' : '';
        named.add('$req$pType ${p.name}');
      }
    }
    final paramParts = <String>[
      ...reqPos,
      if (optPos.isNotEmpty) '[${optPos.join(', ')}]',
      if (named.isNotEmpty) '{${named.join(', ')}}',
    ];
    final fnStr = '$retStr Function$typeParams(${paramParts.join(', ')})';
    if (type.nullabilitySuffix == NullabilitySuffix.question) {
      return '($fnStr)?';
    }
    return fnStr;
  }

  if (type is InterfaceType) {
    final name = _qualifiedTypeElementName(
      type.element,
      library,
      ownerClass: ownerClass,
    );
    final args = type.typeArguments.isEmpty
        ? ''
        : '<${type.typeArguments.map((t) => _formatTypeInLibraryScope(t, library, ownerClass: ownerClass)).join(', ')}>';
    final q = type.nullabilitySuffix == NullabilitySuffix.question ? '?' : '';
    return '$name$args$q';
  }

  return type.getDisplayString();
}

String _qualifiedTypeElementName(
  Element targetElement,
  LibraryElement library, {
  required ClassElement ownerClass,
}) {
  final baseTarget = targetElement.baseElement;
  final name = baseTarget.name;
  if (name == null || name.isEmpty) {
    throw InvalidGenerationSourceError(
      'Token type on "${ownerClass.name}" references an unnamed declaration.',
      element: ownerClass,
    );
  }

  if (!baseTarget.isAccessibleIn(library)) {
    throw InvalidGenerationSourceError(
      'Token type "$name" on "${ownerClass.name}" is private to '
      '"${baseTarget.library?.uri}" and cannot be referenced in generated '
      'part code for "${library.uri}".',
      element: ownerClass,
    );
  }

  final libScope = library.firstFragment.scope;
  final unprefixed = libScope.lookup(name).getter;
  if (unprefixed != null && unprefixed.baseElement == baseTarget) {
    return name;
  }

  for (final prefix in library.firstFragment.prefixes) {
    final prefixName = prefix.name;
    if (prefixName == null || prefixName.isEmpty) continue;
    if (prefix.fragments.every((f) => f.isDeferred)) continue;
    final prefixInScope = libScope.lookup(prefixName).getter;
    if (prefixInScope is! PrefixElement) continue;
    final looked = prefix.scope.lookup(name).getter;
    if (looked != null && looked.baseElement == baseTarget) {
      return '$prefixName.$name';
    }
  }

  throw InvalidGenerationSourceError(
    'Token type "$name" (from "${baseTarget.library?.uri}") on '
    '"${ownerClass.name}" is not imported in "${library.uri}"; import it so '
    'the generated part file can reference "$name".',
    element: ownerClass,
  );
}

ScannerConfigSpec _readScannerConfig(DartObject obj, ClassElement cls) {
  final modeIndex = obj.getField('mode')?.getField('index')?.toIntValue();
  final unicode = obj.getField('unicode')?.toBoolValue();
  final strategyIndex = obj
      .getField('codeStrategy')
      ?.getField('index')
      ?.toIntValue();
  final layoutIndex = obj
      .getField('tableLayout')
      ?.getField('index')
      ?.toIntValue();
  final maxRepeat = obj.getField('maxRepeat')?.toIntValue();
  final maxTnfaStates = obj.getField('maxTnfaStates')?.toIntValue();
  final maxTdfaStates = obj.getField('maxTdfaStates')?.toIntValue();

  if (modeIndex == null ||
      unicode == null ||
      strategyIndex == null ||
      layoutIndex == null ||
      maxRepeat == null) {
    throw InvalidGenerationSourceError(
      'Unable to evaluate constant @ScannerConfig on "${cls.name}".',
      element: cls,
    );
  }

  return ScannerConfigSpec(
    mode: ScannerMode.values[modeIndex],
    unicode: unicode,
    codeStrategy: CodeStrategy.values[strategyIndex],
    tableLayout: TableLayout.values[layoutIndex],
    maxRepeat: maxRepeat,
    maxTnfaStates: maxTnfaStates,
    maxTdfaStates: maxTdfaStates,
  );
}

(String, String, bool, List<ConstructorParamBinding>)
_extractConstructorBinding(
  ClassElement cls,
  ParsedLibraryResult? parsedLib,
  TypeSystem typeSystem,
) {
  final className = cls.name!;
  var generatedClassName = '_\$$className';
  final generatedFactories = <ConstructorElement>[];
  String? explicitGeneratedName;

  for (final ctor in cls.constructors) {
    if (!ctor.isFactory || !ctor.isOriginDeclaration) continue;
    final decl = parsedLib?.getFragmentDeclaration(ctor.firstFragment);
    final node = decl?.node;
    if (node is! ConstructorDeclaration) continue;
    final redirected = node.redirectedConstructor;
    if (redirected == null) continue;

    if (_isRedirectingToExistingNonGeneratedClass(ctor, redirected)) {
      continue;
    }

    if (redirected.type.importPrefix != null) {
      throw InvalidGenerationSourceError(
        'Redirecting factory "${ctor.displayName}" on "$className" cannot use '
        'an import prefix ("${redirected.type.importPrefix!.name.lexeme}") for '
        'a generated scanner class.',
        element: ctor,
      );
    }

    if (redirected.name != null) {
      throw InvalidGenerationSourceError(
        'Redirecting factory on "$className" must redirect to the unnamed '
        'constructor of the generated class '
        '(for example, "= _\$$className;").',
        element: ctor,
      );
    }

    if (ctor.isConst) {
      throw InvalidGenerationSourceError(
        'Redirecting factory "${ctor.displayName}" on "$className" cannot be '
        'const because Scanner subclasses are stateful.',
        element: ctor,
      );
    }

    final targetName = redirected.type.name.lexeme;
    if (explicitGeneratedName != null && explicitGeneratedName != targetName) {
      throw InvalidGenerationSourceError(
        'Scanner class "$className" cannot redirect factories to multiple '
        'generated classes ("$explicitGeneratedName" and "$targetName").',
        element: ctor,
      );
    }
    explicitGeneratedName = targetName;
    generatedClassName = targetName;
    generatedFactories.add(ctor);
  }

  final genCtors = <ConstructorElement>[
    for (final c in cls.constructors)
      if (c.isGenerative && !c.isOriginImplicitDefault) c,
  ];

  if (genCtors.isEmpty) {
    throw InvalidGenerationSourceError(
      'Scanner class "$className" must declare a generative constructor '
      'forwarding source to super (for example, '
      '"$className._(super.source, {super.sourceUrl});").',
      element: cls,
    );
  }

  // Prefer `_` if present, else unnamed (`new`), else the first generative
  // constructor in declaration order.
  var chosen = genCtors.first;
  for (final c in genCtors) {
    if (c.name == '_') {
      chosen = c;
      break;
    }
  }
  if (chosen.name != '_') {
    for (final c in genCtors) {
      if (c.name == 'new') {
        chosen = c;
        break;
      }
    }
  }

  final rawCtorName = chosen.name ?? 'new';
  final ctorName = rawCtorName == 'new' ? '' : rawCtorName;

  final ctorParams = <ConstructorParamBinding>[];
  var hasSourceUrl = false;
  for (final p in chosen.formalParameters) {
    final pName = p.name;
    if (pName == null || pName.isEmpty) {
      throw InvalidGenerationSourceError(
        'Constructor parameter on "$className" must have a name.',
        element: p,
      );
    }
    if (p.isNamed && pName == 'sourceUrl') {
      hasSourceUrl = true;
    }
    final kind = _paramKindOf(p);
    ctorParams.add(ConstructorParamBinding(name: pName, kind: kind));
  }

  // Verify parameter-by-parameter signature compatibility for every redirecting
  // factory targeting the generated class.
  for (final redirectingFactory in generatedFactories) {
    _validateFactoryMatchesGenerativeCtor(
      className: className,
      ctorName: ctorName,
      redirectingFactory: redirectingFactory,
      chosen: chosen,
      typeSystem: typeSystem,
    );
  }

  return (generatedClassName, ctorName, hasSourceUrl, ctorParams);
}

ConstructorParamKind _paramKindOf(FormalParameterElement p) =>
    p.isRequiredPositional
    ? ConstructorParamKind.requiredPositional
    : p.isOptionalPositional
    ? ConstructorParamKind.optionalPositional
    : p.isRequiredNamed
    ? ConstructorParamKind.requiredNamed
    : ConstructorParamKind.optionalNamed;

void _validateFactoryMatchesGenerativeCtor({
  required String className,
  required String ctorName,
  required ConstructorElement redirectingFactory,
  required ConstructorElement chosen,
  required TypeSystem typeSystem,
}) {
  final targetCtorLabel = '$className${ctorName.isEmpty ? '' : '.$ctorName'}';
  final fParams = redirectingFactory.formalParameters;
  final cParams = chosen.formalParameters;

  final fPos = <FormalParameterElement>[
    for (final p in fParams)
      if (p.isPositional) p,
  ];
  final cPos = <FormalParameterElement>[
    for (final p in cParams)
      if (p.isPositional) p,
  ];

  if (fPos.length != cPos.length) {
    throw InvalidGenerationSourceError(
      'Redirecting factory "${redirectingFactory.displayName}" has '
      '${fPos.length} positional parameter(s), which does not match '
      'generative constructor "$targetCtorLabel" '
      '(${cPos.length} positional parameter(s)).',
      element: redirectingFactory,
    );
  }

  for (var i = 0; i < fPos.length; i++) {
    final fp = fPos[i];
    final cp = cPos[i];
    if (_paramKindOf(fp) != _paramKindOf(cp)) {
      throw InvalidGenerationSourceError(
        'Positional parameter ${i + 1} ("${fp.name}") on redirecting factory '
        '"${redirectingFactory.displayName}" must match required/optional '
        'status of parameter "${cp.name}" on "$targetCtorLabel".',
        element: fp,
      );
    }
    if (!typeSystem.isSubtypeOf(fp.type, cp.type)) {
      throw InvalidGenerationSourceError(
        'Positional parameter ${i + 1} ("${fp.name}") on redirecting factory '
        '"${redirectingFactory.displayName}" has type '
        '"${fp.type.getDisplayString()}", which is not assignable to '
        '"${cp.type.getDisplayString()}" on "$targetCtorLabel".',
        element: fp,
      );
    }
  }

  final fNamed = <String, FormalParameterElement>{
    for (final p in fParams)
      if (p.isNamed && p.name != null) p.name!: p,
  };
  final cNamed = <String, FormalParameterElement>{
    for (final p in cParams)
      if (p.isNamed && p.name != null) p.name!: p,
  };

  for (final entry in fNamed.entries) {
    final name = entry.key;
    final fp = entry.value;
    final cp = cNamed[name];
    if (cp == null) {
      throw InvalidGenerationSourceError(
        'Named parameter "$name" on redirecting factory '
        '"${redirectingFactory.displayName}" does not exist on generative '
        'constructor "$targetCtorLabel".',
        element: fp,
      );
    }
    if (_paramKindOf(fp) != _paramKindOf(cp)) {
      throw InvalidGenerationSourceError(
        'Named parameter "$name" on redirecting factory '
        '"${redirectingFactory.displayName}" must match `required` status of '
        '"$name" on "$targetCtorLabel".',
        element: fp,
      );
    }
    if (!typeSystem.isSubtypeOf(fp.type, cp.type)) {
      throw InvalidGenerationSourceError(
        'Named parameter "$name" on redirecting factory '
        '"${redirectingFactory.displayName}" has type '
        '"${fp.type.getDisplayString()}", which is not assignable to '
        '"${cp.type.getDisplayString()}" on "$targetCtorLabel".',
        element: fp,
      );
    }
  }

  for (final name in cNamed.keys) {
    if (!fNamed.containsKey(name)) {
      throw InvalidGenerationSourceError(
        'Redirecting factory "${redirectingFactory.displayName}" is missing '
        'named parameter "$name" declared on generative constructor '
        '"$targetCtorLabel".',
        element: redirectingFactory,
      );
    }
  }
}

RuleReturnKind _classifyReturnKind({
  required MethodElement method,
  required LibraryElement library,
  required DartType tokenDartType,
  required DartType? nullableTokenType,
  required bool isVoidScanner,
}) {
  final retType = method.returnType;
  final baseMethod = method.baseElement;
  final ts = library.typeSystem;

  final nonNullRet = ts.promoteToNonNull(retType);
  final nonNullTok = isVoidScanner ? null : ts.promoteToNonNull(tokenDartType);
  if (nonNullRet.isDartAsyncFuture &&
      !(nonNullTok != null &&
          (nonNullTok.isDartAsyncFuture || nonNullTok.isDartAsyncFutureOr))) {
    throw InvalidGenerationSourceError(
      '@ScanRule method "${baseMethod.name}" cannot return a Future '
      '("${retType.getDisplayString()}") in synchronous scan() unless the '
      'scanner explicitly declares Scanner<Future<...>>.',
      element: baseMethod,
    );
  }

  if (retType is VoidType || retType is NeverType) {
    return RuleReturnKind.voidSkip;
  }
  if (isVoidScanner) {
    throw InvalidGenerationSourceError(
      '@ScanRule method "${baseMethod.name}" on Scanner<void> must return '
      'void or Never, got "${retType.getDisplayString()}".',
      element: baseMethod,
    );
  }

  // `Null` can only ever evaluate to `null`; invoking it via `voidSkip` avoids
  // `final result = _ws();` inferring `dynamic` under Dart type inference.
  if (retType.isDartCoreNull) {
    return RuleReturnKind.voidSkip;
  }

  if (retType is! DynamicType && ts.isSubtypeOf(retType, tokenDartType)) {
    if (!ts.isNullable(tokenDartType) || !ts.isNullable(retType)) {
      return RuleReturnKind.value;
    }
    return RuleReturnKind.nullableValue;
  }

  if (retType is! DynamicType &&
      nullableTokenType != null &&
      ts.isSubtypeOf(retType, nullableTokenType)) {
    return RuleReturnKind.nullableValue;
  }

  if (tokenDartType is DynamicType) {
    return RuleReturnKind.nullableValue;
  }

  throw InvalidGenerationSourceError(
    '@ScanRule method "${baseMethod.name}" return type '
    '"${retType.getDisplayString()}" is not assignable to '
    '"${tokenDartType.getDisplayString()}?" or void.',
    element: baseMethod,
  );
}

RuleSpec _readRuleSpec({
  required MethodElement method,
  required String methodName,
  required DartObject annotationObject,
  required ScannerConfigSpec config,
  required ParsedLibraryResult? parsedLib,
  required int annotationIndex,
}) {
  final pattern = annotationObject.getField('pattern')?.toStringValue();
  final isLiteral = annotationObject.getField('isLiteral')?.toBoolValue();
  final caseSensitive = annotationObject
      .getField('caseSensitive')
      ?.toBoolValue();
  final multiLine = annotationObject.getField('multiLine')?.toBoolValue();
  final dotAll = annotationObject.getField('dotAll')?.toBoolValue();

  if (pattern == null ||
      isLiteral == null ||
      caseSensitive == null ||
      multiLine == null ||
      dotAll == null) {
    throw InvalidGenerationSourceError(
      'Unable to evaluate constant @ScanRule annotation on "$methodName".',
      element: method,
    );
  }

  if (isLiteral) {
    if (pattern.isEmpty) {
      final argNode = _findAnnotationPatternNode(
        method,
        parsedLib,
        annotationIndex,
      );
      if (argNode != null) {
        throw InvalidGenerationSourceError(
          'Rule "$methodName" matches the empty string "", which is not '
          'allowed in a looping Scanner.',
          node: argNode,
        );
      }
      throw InvalidGenerationSourceError(
        'Rule "$methodName" matches the empty string "", which is not '
        'allowed in a looping Scanner.',
        element: method,
      );
    }
    return RuleSpec(
      methodName,
      RulePattern.string(pattern, caseSensitive: caseSensitive),
    );
  }

  // Parse the regular expression upfront so syntax/non-regular construct
  // errors pinpoint the exact `@ScanRule(...)` pattern argument and offset!
  try {
    parseRegex(
      pattern,
      unicode: config.unicode,
      caseSensitive: caseSensitive,
      multiLine: multiLine,
      dotAll: dotAll,
      maxRepeat: config.maxRepeat,
    );
  } on SourceSpanFormatException catch (e) {
    final argNode = _findAnnotationPatternNode(
      method,
      parsedLib,
      annotationIndex,
    );
    final patOffset = e.span?.start.offset;
    final offsetDetail = patOffset == null
        ? ''
        : ' (at pattern offset $patOffset)';
    final message =
        'Invalid @ScanRule pattern on "$methodName"$offsetDetail: ${e.message}';
    if (argNode != null) {
      throw InvalidGenerationSourceError(message, node: argNode);
    }
    throw InvalidGenerationSourceError(message, element: method);
  }

  return RuleSpec(
    methodName,
    RulePattern.regexp(
      pattern,
      caseSensitive: caseSensitive,
      multiLine: multiLine,
      dotAll: dotAll,
    ),
  );
}

AstNode? _findAnnotationPatternNode(
  MethodElement method,
  ParsedLibraryResult? parsedLib,
  int annotationIndex,
) {
  if (parsedLib == null) {
    return null;
  }
  final decl = parsedLib.getFragmentDeclaration(method.firstFragment);
  final node = decl?.node;
  if (node is! MethodDeclaration) {
    return null;
  }
  if (annotationIndex < 0 || annotationIndex >= node.metadata.length) {
    return null;
  }
  final annNode = node.metadata[annotationIndex];
  final firstArg = annNode.arguments?.arguments.firstOrNull;
  return firstArg ?? annNode;
}

CaptureDartType? _classifyCaptureParamType(DartType nonNullType) {
  if (_fileSpanChecker.isExactlyType(nonNullType)) {
    return CaptureDartType.fileSpan;
  }
  if (_sourceSpanChecker.isExactlyType(nonNullType)) {
    return CaptureDartType.sourceSpan;
  }
  if (nonNullType.isDartCoreString) {
    return CaptureDartType.string;
  }
  if (nonNullType.isDartCoreInt) {
    return CaptureDartType.intType;
  }
  if (nonNullType.isDartCoreDouble) {
    return CaptureDartType.doubleType;
  }
  if (_bigIntChecker.isExactlyType(nonNullType)) {
    return CaptureDartType.bigIntType;
  }
  return null;
}

void _collectNamedCaptureNodes(RegexNode node, Map<String, CaptureNode> out) {
  switch (node) {
    case EmptyNode() || LiteralNode() || CharClassNode() || DotNode():
    case AssertionNode():
      return;
    case SequenceNode(:final children):
      for (final child in children) {
        _collectNamedCaptureNodes(child, out);
      }
    case AlternationNode(:final alternatives):
      for (final alt in alternatives) {
        _collectNamedCaptureNodes(alt, out);
      }
    case QuantifierNode(:final body):
      _collectNamedCaptureNodes(body, out);
    case CaptureNode(:final name, :final body):
      if (name != null) {
        out[name] = node;
      }
      _collectNamedCaptureNodes(body, out);
    case LookaheadNode(:final body):
      _collectNamedCaptureNodes(body, out);
  }
}

List<(ElementAnnotation, DartObject)> _exactAnnotations(
  Element element,
  TypeChecker checker,
) {
  final out = <(ElementAnnotation, DartObject)>[];
  for (final ea in element.metadata.annotations) {
    final value = ea.computeConstantValue();
    final type = value?.type;
    if (value != null && type != null && checker.isExactlyType(type)) {
      out.add((ea, value));
    }
  }
  return out;
}

List<(int, ElementAnnotation, DartObject)> _exactAnnotationsWithIndex(
  Element element,
  TypeChecker checker,
) {
  final out = <(int, ElementAnnotation, DartObject)>[];
  final annotations = element.metadata.annotations;
  for (var i = 0; i < annotations.length; i++) {
    final ea = annotations[i];
    final value = ea.computeConstantValue();
    final type = value?.type;
    if (value != null && type != null && checker.isExactlyType(type)) {
      out.add((i, ea, value));
    }
  }
  return out;
}
