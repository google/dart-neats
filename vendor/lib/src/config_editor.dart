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

import 'dart:io' show File;

import 'package:yaml_edit/yaml_edit.dart' show YamlEditor, wrapAsYamlNode;

import 'context.dart';

/// Edits `vendor.yaml`, keeping its comments and layout.
final class ConfigEditor {
  final File _file;
  final YamlEditor _editor;

  ConfigEditor._(this._file, this._editor);

  /// Reads the `vendor.yaml` of the root package of [ctx].
  factory ConfigEditor.read(VendorContext ctx) {
    final file = File(ctx.resolve('vendor.yaml'));
    return ConfigEditor._(file, YamlEditor(file.readAsStringSync()));
  }

  /// Inserts the patch [slug] at [index] in the patches of the entry [name].
  void insertPatch(String name, int index, String slug) {
    final path = ['vendored_dependencies', name, 'patches'];
    if (_editor.parseAt(path, orElse: () => wrapAsYamlNode(null)).value ==
        null) {
      _editor.update(path, [slug]);
    } else {
      _editor.insertIntoList(path, index, slug);
    }
  }

  /// Writes the edited file.
  void save() => _file.writeAsStringSync(_editor.toString());
}
