// Copyright 2022 Google LLC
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

import 'dart:io' show File, IOException;

import 'package:meta/meta.dart' show sealed;
import 'package:path/path.dart' as p;
import 'package:vendor/src/action/action.dart' show Action, Context;
import 'package:vendor/src/exceptions.dart' show ExitCode, VendorFailure;
import 'package:vendor/src/files.dart' show listDartFiles;
import 'package:vendor/src/rewrite.dart'
    show prefixRewrite, prefixRewriteWithRelative, rewriteDirectives;

@sealed
class ImportRewriteAction extends Action {
  /// Folder within which to make the rewrite, relative to the root package.
  final Uri folder;

  final Uri from;
  final Uri to;

  /// Folders to skip, relative to [folder] with `/` as separator.
  final Set<String> exclude;

  /// Name of the root package, if relative URIs that point to a library under
  /// [from] are to be rewritten too.
  final String? relativeTo;

  ImportRewriteAction({
    required this.folder,
    required this.from,
    required this.to,
    this.exclude = const {},
    this.relativeTo,
  });

  @override
  String get summary => 'rewrite import "$from" -> "$to" in $folder';

  @override
  Future<void> apply(Context ctx) async {
    final root = ctx.rootPackageFolder.toFilePath();
    final absoluteFolder =
        ctx.rootPackageFolder.resolveUri(folder).toFilePath();
    final prefixes = {_asPrefix(from): _asPrefix(to)};
    final rootPackage = relativeTo;

    ctx.log('# Apply: $summary');
    for (final f in listDartFiles(absoluteFolder, exclude: exclude)) {
      final file = File(p.joinAll([absoluteFolder, ...f.split('/')]));
      try {
        final source = await file.readAsString();
        final result = rewriteDirectives(
          source,
          rootPackage == null
              ? prefixRewrite(prefixes)
              : prefixRewriteWithRelative(
                  prefixes,
                  rootPackage: rootPackage,
                  file: p.posix
                      .joinAll(p.split(p.relative(file.path, from: root))),
                ),
        );
        if (result != source) {
          ctx.log('- rewriting "$f"');
          await file.writeAsString(result);
        }
      } on IOException catch (e) {
        throw VendorFailure(
          ExitCode.ioError,
          'unable to rewrite "$f", failure: $e',
        );
      }
    }
  }
}

/// Returns [uri] as a string that ends in a slash.
String _asPrefix(Uri uri) {
  final s = uri.toString();
  return s.endsWith('/') ? s : '$s/';
}
