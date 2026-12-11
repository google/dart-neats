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

import 'dart:convert' show utf8;
import 'dart:io' show File;

import '../context.dart';
import '../root_package.dart';
import 'files.dart';
import 'rewrite.dart';

/// Applies a change of the `import_rewrites` of the root package.
///
/// Every Dart file of the root package of [ctx] is rewritten, except those in
/// the folders of the vendored packages [vendored]:
///  * a rewrite in [desired] and not in [applied] is applied,
///  * a rewrite in [applied] and not in [desired] is reversed, including
///    relative imports of the vendored libraries,
///  * a rewrite with another target has the URIs of the old target replaced.
///
/// Rewrites present in both are left alone, imports written since they were
/// applied may use the package from pub on purpose.
///
/// Returns the paths of the files that changed, relative to the root package.
List<String> rewriteRootImports(
  VendorContext ctx, {
  required String rootPackageName,
  required Map<String, String> applied,
  required Map<String, String> desired,
  required Iterable<String> vendored,
}) {
  final forward = {
    for (final MapEntry(key: from, value: to) in desired.entries)
      if (!applied.containsKey(from))
        'package:$from/': vendoredPrefix(rootPackageName, to),
  };
  final backward = {
    for (final MapEntry(key: from, value: to) in applied.entries)
      if (desired[from] != to)
        vendoredPrefix(rootPackageName, to): switch (desired[from]) {
          final target? => vendoredPrefix(rootPackageName, target),
          null => 'package:$from/',
        },
  };
  if (forward.isEmpty && backward.isEmpty) {
    return const [];
  }

  final rewritten = <String, String>{};
  final files = listDartFiles(
    ctx.root,
    exclude: {for (final name in vendored) '$thirdPartyFolder/$name'},
  );
  for (final path in files) {
    final String source;
    try {
      source = utf8.decode(File(ctx.resolve(path)).readAsBytesSync());
    } on FormatException {
      // Not a Dart library, those are UTF-8.
      continue;
    }
    final apply = prefixRewrite(forward);
    final reverse = prefixRewriteWithRelative(
      backward,
      rootPackageName: rootPackageName,
      file: path,
    );
    final result = rewriteDirectives(
      source,
      (uri) => apply(uri) ?? reverse(uri),
    );
    if (result != source) {
      rewritten[path] = result;
    }
  }
  // Nothing is written before every file has been read and rewritten.
  for (final MapEntry(key: path, value: contents) in rewritten.entries) {
    File(ctx.resolve(path)).writeAsStringSync(contents);
  }
  return rewritten.keys.toList();
}
