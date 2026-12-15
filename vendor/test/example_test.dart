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

import 'package:checks/checks.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';
import 'package:vendor/src/model/config.dart';
import 'package:vendor/src/model/lock.dart';
import 'package:vendor/src/patch_file.dart';
import 'package:vendor/src/version.dart';
import 'package:yaml/yaml.dart' show loadYaml;

import 'checks_ext.dart';

void main() {
  test('the example is in sync with this version', () {
    final config = VendorConfig.fromYaml(
      File('example/vendor.yaml').readAsStringSync(),
    );
    final lock = VendorLock.fromYaml(
      File('example/vendor.lock').readAsStringSync(),
    );
    check(lock.version.toString()).equals(packageVersion);
    check(lock.rootPackage).equals('example');
    check(lock.importRewrites).deepEquals(config.importRewrites);
    check(lock.dependencies.keys).deepEquals(config.dependencies.keys);
    for (final MapEntry(key: name, value: dependency)
        in config.dependencies.entries) {
      check(lock.dependencies[name]!.differences(dependency)).isEmpty();
      check(Directory('example/lib/src/third_party/$name/lib').existsSync())
          .isTrue();
      for (final slug in dependency.patches) {
        final patch = PatchFile.parse(
          File('example/${patchPath(name, slug)}').readAsBytesSync(),
        );
        check(patch.description).isNotEmpty();
        check(patch.diff).text.startsWith('diff --git ');
      }
    }
  });

  test('skills follow the layout of package:skills', () {
    final skills = Directory('skills').listSync().whereType<Directory>();
    check(skills).isNotEmpty();
    for (final skill in skills) {
      final name = p.basename(skill.path);
      check(name).startsWith('vendor-');
      final contents = File(p.join(skill.path, 'SKILL.md')).readAsStringSync();
      final frontMatter = loadYaml(contents.split('---')[1]) as Map;
      check(frontMatter['name']).equals(name);
      check(frontMatter['description']).isA<String>().isNotEmpty();
    }
  });
}
