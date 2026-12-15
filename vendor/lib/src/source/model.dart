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

import 'package:pubspec_parse/pubspec_parse.dart' show Pubspec;

import '../model/lock.dart' show LockedSource;
import '../store/tree_store.dart' show TreeId, TreeStore;

/// The pristine files of a package, stored in a [TreeStore].
final class Upstream({
  /// Tree holding the files of the package.
  required final TreeId tree,

  /// The source the files came from, pinned.
  required final LockedSource source,

  /// The `pubspec.yaml` of the package.
  required final Pubspec pubspec,

  /// The entries of the package that are not in [tree]: they are not files,
  /// such as symbolic links and submodules, or their path cannot be used.
  /// These cannot be vendored.
  required final List<UnsupportedEntry> unsupportedEntries,
});

/// An entry of a package that cannot be vendored: it is not a file, or its
/// path cannot be used.
final class UnsupportedEntry(
  /// Path relative to the package, with `/` as separator.
  final String path,

  /// What the entry is, for example `symbolic link to a folder`.
  final String reason,
);

extension UnsupportedEntries on List<UnsupportedEntry> {
  /// The entry at [path], or `null` if there is none.
  UnsupportedEntry? at(String path) =>
      where((entry) => entry.path == path).firstOrNull;
}
