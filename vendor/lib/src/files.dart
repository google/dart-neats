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

import 'dart:io' show Directory, File;

import 'package:path/path.dart' as p;

/// Lists the Dart files of the package in [folder].
///
/// Returns paths relative to [folder] with `/` as separator, in sorted order.
///
/// The following are skipped:
///  * files and folders whose name starts with a dot, such as `.dart_tool/`,
///  * folders of nested packages, that is folders with a `pubspec.yaml`,
///  * folders listed in [exclude], given relative to [folder] with `/` as
///    separator,
///  * links.
List<String> listDartFiles(String folder, {Set<String> exclude = const {}}) {
  final result = <String>[];

  void visit(Directory directory, String prefix) {
    for (final entity in directory.listSync(followLinks: false)) {
      final name = p.basename(entity.path);
      if (name.startsWith('.')) {
        continue;
      }
      final path = prefix.isEmpty ? name : '$prefix/$name';
      if (entity is File && name.endsWith('.dart')) {
        result.add(path);
      }
      if (entity is Directory &&
          !exclude.contains(path) &&
          !File(p.join(entity.path, 'pubspec.yaml')).existsSync()) {
        visit(entity, path);
      }
    }
  }

  final directory = Directory(folder);
  if (directory.existsSync()) {
    visit(directory, '');
  }
  return result..sort();
}
