## v1.0.0

This release is a redesign. Projects vendored with 0.9.x are not migrated:
delete `lib/src/third_party/vendor-state.yaml` and the vendored folders, then
run `dart run vendor`.

 * `vendor.lock` replaces `lib/src/third_party/vendor-state.yaml`, and pins the
   sha256 of archives and the commit of git sources.
 * Commands are `add`, `remove`, `upgrade`, `sync` (the default), `verify`,
   `status`, `patch list`, `patch new`, `patch fixup`, `patch pop`,
   `patch push`, `continue` and `abort`. The `--dry-run` flag is gone.
 * Changes to vendored code are kept as patch files, listed under `patches` in
   `vendor.yaml`, and merged when the vendored package is upgraded.
 * Packages can be vendored from git repositories.
 * An entry in `vendor.yaml` names its source with `hosted` or `git`:
   `hosted: {version: ...}` replaces the `version` key.
 * `language_version` in `vendor.yaml` controls the `// @dart=` markers of
   vendored code.
 * Vendored code is formatted, and its `analysis_options.yaml` is replaced by
   one without lints.
 * Import rewrites cover every Dart file of the root package, and `part`,
   `part of` and `/// @docImport` directives.
 * `git` 2.32 and Dart 3.13 or newer are required.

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
