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
  ///
  /// A missing file is an empty one, [save] creates it.
  factory ConfigEditor.read(VendorContext ctx) {
    final file = File(ctx.resolve('vendor.yaml'));
    return ConfigEditor._(
      file,
      YamlEditor(file.existsSync() ? file.readAsStringSync() : ''),
    );
  }

  /// The contents of the file with the edits made so far.
  String get contents => _editor.toString();

  Object? _valueAt(List<Object?> path) =>
      _editor.parseAt(path, orElse: () => wrapAsYamlNode(null)).value;

  /// Sets the value at [path], creating the mappings that hold it.
  void _set(List<Object?> path, Object? value) {
    for (var i = 0; i < path.length; i++) {
      if (_valueAt(path.sublist(0, i)) == null) {
        Object? nested = value;
        for (final key in path.sublist(i).reversed) {
          nested = {key: nested};
        }
        _editor.update(path.sublist(0, i), nested);
        return;
      }
    }
    _editor.update(path, value);
  }

  /// Adds the entry [name] with the keys in [entry] to the vendored
  /// dependencies.
  void addDependency(String name, Map<String, Object?> entry) =>
      _set(['vendored_dependencies', name], entry);

  /// Adds a rewrite of [package] to the vendored folder [name] for the root
  /// package.
  void addRootRewrite(String package, String name) =>
      _set(['import_rewrites', package], name);

  /// Removes the entry [name] and every rewrite to it.
  void removeDependency(String name) {
    _editor.remove(['vendored_dependencies', name]);
    void removeRewrites(List<Object?> path) {
      final rewrites = _valueAt(path);
      if (rewrites is! Map) {
        return;
      }
      for (final MapEntry(key: package, value: target) in rewrites.entries) {
        if (target == name) {
          _editor.remove([...path, package]);
        }
      }
    }

    removeRewrites(['import_rewrites']);
    final dependencies = _valueAt(['vendored_dependencies']);
    if (dependencies is Map) {
      for (final other in dependencies.keys) {
        removeRewrites(['vendored_dependencies', other, 'import_rewrites']);
      }
    }
  }

  /// Sets the key [key] of the entry [name] to [value].
  ///
  /// [key] is a path of keys within the entry, such as `['git', 'ref']`.
  void setEntry(String name, List<String> key, Object? value) =>
      _set(['vendored_dependencies', name, ...key], value);

  /// Inserts the patch [slug] at [index] in the patches of the entry [name].
  void insertPatch(String name, int index, String slug) {
    final path = ['vendored_dependencies', name, 'patches'];
    if (_valueAt(path) == null) {
      _editor.update(path, [slug]);
    } else {
      _editor.insertIntoList(path, index, slug);
    }
  }

  /// Writes the edited file.
  void save() => _file.writeAsStringSync(
    contents.endsWith('\n') ? contents : '$contents\n',
  );
}
