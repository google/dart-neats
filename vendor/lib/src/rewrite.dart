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

import 'package:analyzer/dart/analysis/utilities.dart' show parseString;
import 'package:analyzer/dart/ast/ast.dart';
import 'package:analyzer/dart/ast/visitor.dart' show RecursiveAstVisitor;
import 'package:path/path.dart' as p;

/// Maps the URI of a directive to its replacement.
///
/// Returns `null` when the URI is to be left alone.
typedef UriRewrite = String? Function(String uri);

/// Rewrites the URIs of the directives in the Dart [source] using [rewrite].
///
/// The following URIs are passed to [rewrite]:
///  * `import` and `export` directives, including their `if` configurations,
///  * `part` directives,
///  * `part of` directives that use a URI,
///  * `/// @docImport` directives in documentation comments.
///
/// Directives are rewritten even when the rest of [source] has syntax errors.
///
/// When [languageVersion] is given, of the form `X.Y`, the `// @dart=` marker
/// of [source] is set to it: a marker is replaced, a file without marker gets
/// one at the top. This goes for libraries and parts alike, a part must have
/// the marker of its library.
String rewriteDirectives(
  String source,
  UriRewrite rewrite, {
  String? languageVersion,
}) {
  final unit = parseString(content: source, throwIfDiagnostics: false).unit;
  final visitor = _DirectiveVisitor();
  unit.accept(visitor);

  // Replacements as (offset, end, text), applied in source order.
  final edits = <(int, int, String)>[];
  for (final literal in visitor.uris) {
    final uri = literal.stringValue;
    if (literal.isSynthetic || uri == null) {
      continue;
    }
    final replacement = rewrite(uri);
    if (replacement == null || replacement == uri) {
      continue;
    }
    // Keep double quotes when the literal has them, otherwise use single.
    final quote = (literal is SingleStringLiteral && !literal.isSingleQuoted)
        ? '"'
        : "'";
    edits.add((literal.offset, literal.end, '$quote$replacement$quote'));
  }
  if (languageVersion != null) {
    final marker = unit.languageVersionToken;
    if (marker != null) {
      edits.add((marker.offset, marker.end, '// @dart=$languageVersion'));
    } else {
      final offset = unit.scriptTag?.end ?? 0;
      edits.add((
        offset,
        offset,
        offset == 0
            ? '// @dart=$languageVersion\n\n'
            : '\n// @dart=$languageVersion\n',
      ));
    }
  }
  edits.sort((a, b) => a.$1.compareTo(b.$1));

  final result = StringBuffer();
  var offset = 0;
  for (final (start, end, text) in edits) {
    result.write(source.substring(offset, start));
    result.write(text);
    offset = end;
  }
  result.write(source.substring(offset));
  return result.toString();
}

/// Creates a [UriRewrite] replacing prefixes of URIs.
///
/// A URI starting with a key of [prefixes] has that prefix replaced by the
/// value. Keys and values usually end in a slash, for example
/// `package:foo/` -> `package:myapp/src/third_party/foo/lib/`.
UriRewrite prefixRewrite(Map<String, String> prefixes) => (uri) {
  for (final MapEntry(key: from, value: to) in prefixes.entries) {
    if (uri.startsWith(from) && uri.length > from.length) {
      return to + uri.substring(from.length);
    }
  }
  return null;
};

/// Creates a [UriRewrite] like [prefixRewrite] that also matches relative
/// URIs.
///
/// A relative URI in [file] that points into `lib/` of [rootPackage] is
/// treated as the `package:` URI of the library it points to. Both [file] and
/// the folder `lib/` are relative to the root package folder, and [file] uses
/// `/` as separator.
UriRewrite prefixRewriteWithRelative(
  Map<String, String> prefixes, {
  required String rootPackage,
  required String file,
}) {
  final rewrite = prefixRewrite(prefixes);
  return (uri) {
    final parsed = Uri.tryParse(uri);
    if (parsed == null || parsed.hasScheme || parsed.hasAuthority) {
      return rewrite(uri);
    }
    final target = p.posix.normalize(
      p.posix.join(p.posix.dirname(file), parsed.path),
    );
    if (!target.startsWith('lib/')) {
      return null;
    }
    return rewrite('package:$rootPackage/${target.substring('lib/'.length)}');
  };
}

final class _DirectiveVisitor extends RecursiveAstVisitor<void> {
  final uris = <StringLiteral>[];

  @override
  void visitImportDirective(ImportDirective node) {
    _addNamespaceDirective(node);
    super.visitImportDirective(node);
  }

  @override
  void visitExportDirective(ExportDirective node) {
    _addNamespaceDirective(node);
    super.visitExportDirective(node);
  }

  @override
  void visitPartDirective(PartDirective node) {
    uris.add(node.uri);
    super.visitPartDirective(node);
  }

  @override
  void visitPartOfDirective(PartOfDirective node) {
    final uri = node.uri;
    if (uri != null) {
      uris.add(uri);
    }
    super.visitPartOfDirective(node);
  }

  @override
  void visitComment(Comment node) {
    for (final docImport in node.docImports) {
      _addNamespaceDirective(docImport.import);
    }
    super.visitComment(node);
  }

  void _addNamespaceDirective(NamespaceDirective node) {
    uris.add(node.uri);
    for (final configuration in node.configurations) {
      uris.add(configuration.uri);
    }
  }
}
