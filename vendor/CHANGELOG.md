## v1.0.0-wip

This release is a redesign. Projects vendored with 0.9.x are not migrated:
delete `lib/src/third_party/vendor-state.yaml` and the vendored folders, then
run `dart run vendor`.

 * `vendor.lock` in the root package replaces
   `lib/src/third_party/vendor-state.yaml`. It records the configuration as
   applied, the package repository and the sha256 of every archive.
 * Archives are checked against the sha256 in `vendor.lock`.
 * `dart run vendor` has commands: `sync` (the default), `verify` and `status`.
   All of them take `--json`. The `--dry-run` flag is gone, `status` and
   `verify` report what `sync` would change.
 * `vendor add <package>` vendors a package like `dart pub add` adds one: it
   writes the entry in `vendor.yaml`, raises the SDK constraint and adds the
   dependencies of the package to `pubspec.yaml`, rewrites imports and removes
   the package from `pubspec.yaml`. `vendor remove <name>` reverses it and
   `vendor upgrade <name>` changes the version.
 * Changes to vendored code are kept as patches: `patches` in `vendor.yaml`
   lists them in order, the files are
   `lib/src/third_party/patch/<name>-<slug>.patch`.
 * `patch new`, `patch fixup`, `patch pop` and `patch push` create patches and
   move through the stack of a vendored package.
 * `sync` merges the patches when the vendored package below them changes, and
   rewrites the patch files. `continue` and `abort` deal with conflicts.
 * `sync` refuses to overwrite changes in a vendored folder that are not in a
   patch, unless `--force` is given.
 * A vendored folder is built in `.dart_tool/vendor/` and renamed into place,
   a failure no longer leaves a folder half written.
 * Only folders named in `vendor.lock` are replaced or deleted, other code in
   `lib/src/third_party/` is treated like the rest of the root package. `sync`
   fails when a folder it is about to create exists.
 * The `analysis_options.yaml` of a vendored package is replaced by a generated
   one that enables no lints and keeps the original as a comment.
 * Vendored Dart files are formatted with `dart format`.
 * Text files are vendored with LF line endings. CR LF and LF are the same in
   the files that are checked in, and files keep the line endings they have.
 * File modes are ignored, no vendored file is executable.
 * Commands require the package configuration that `dart pub get` writes.
 * Commands in the same root package run one at a time.
 * `language_version` in `vendor.yaml` controls the `// @dart=` markers of a
   vendored package: `inherit` (the default), `upstream` or `X.Y`.
 * `sync` and `verify` fail when a vendored package requires a newer Dart SDK
   than the root package allows.
 * `hosted` in `vendor.yaml` names the package repository of an entry.
 * `git` in `vendor.yaml` vendors a package from a git repository, with `url`,
   `ref` and `path`. The commit is pinned in `vendor.lock`. A symbolic link to
   a file of the repository is vendored as that file.
 * Archives are extracted with `dart pub unpack`.
 * `git` 2.32 or newer is required. Only `git fetch` reads the git
   configuration of the user.
 * Import rewrites of the root package are applied to every Dart file in it,
   not only to `lib/`, `test/`, `bin/` and `benchmark/`. Nested packages and
   folders of vendored packages are skipped.
 * URIs in `part`, `part of` and `/// @docImport` directives are rewritten.
 * Directives are rewritten in files that have syntax errors, and in files that
   use language features newer than the language version of the root package.
 * Relative imports of a vendored package are rewritten when its import rewrite
   is removed.
 * The default package repository is `https://pub.dev`.
 * Paths are handled correctly on Windows.
 * Dart 3.9 or newer is required.

## v0.9.8
 * Bump `package:analyzer` to `^10.0.0`.

## v0.9.7
 * Bump constraint on `package:tar` to `^2.0.0`.

## v0.9.6
 * Bump `package:analyzer` to `>= 2.7.0 <7.0.0`.

## v0.9.5
 * Bump `package:http` to `^1.0.0`.

## v0.9.4
 * Bump lower-bound SDK constraint to `2.14`.

## v0.9.3
 * Added `topics` to `pubspec.yaml`.

## v0.9.2
 * Fix import-path rewriting logic.
 * Bump `package:analyzer` to `>= 2.7.0 <6.0.0`.

## v0.9.1

 * Bump `package:analyzer` to `>= 2.7.0 <5.0.0`.

## v0.9.0

 * Initial release.
